import std/[asyncdispatch, httpcore, strutils, tables, times]
import requests/[client, ffi, profiles]

export httpcore

const
  curlLib {.strdefine: "requestsCurlLib".} = "libcurl-impersonate.so"

  optNoBody = CURLoption(44)
  optFreshConnect = CURLoption(74)
  optSuppressConnectHeaders = CURLoption(265)
  optProtocolsStr = CURLoption(10318)
  moptMaxConnects = CURLMoption(6)
  writePause = csize_t(0x10000001)

  maxStreamBuffer = 1024 * 1024
  streamIdleSecs = 30.0
  maxPollMs = 10

proc curl_easy_pause(h: CURL; bitmask: cint): CURLcode
  {.cdecl, importc, dynlib: curlLib.}

type
  HttpError* = object of CatchableError

  RequestKind* = enum
    rkXhr
    rkNavigate

  HttpResponse* = ref object
    code*: int
    headers*: HttpHeaders
    body*: string

  Transfer = ref object
    easy: CURL
    slist: ptr curl_slist
    sink: Sink
    payload: string
    resp: HttpResponse
    chunk: string
    streaming, paused, headersDone, done, dirty: bool
    rc: CURLcode
    lastActivity: float
    waiter: Future[void]

  HttpStream* = ref object
    transfer: Transfer

var
  multi: CURLM
  active: Table[pointer, Transfer]
  driving: bool
  config: Session
  proxyUrl, proxyAuth: string
  maxConns = 100

proc status*(r: HttpResponse): string =
  $HttpCode(min(r.code, 599))

proc makeProfile(target: string): Profile =
  let engine =
    if target.startsWith("firefox"): eFirefox
    elif target.startsWith("safari"): eSafari
    else: eChromium
  Profile(name: target, target: target, engine: engine)

proc setImpersonate*(target: string) =
  if config.isNil:
    config = newSession()
  let h = curl_easy_init()
  defer: curl_easy_cleanup(h)
  if not curl_easy_impersonate(h, target.cstring, 1).curlOk:
    raise newException(ValueError,
      "libcurl-impersonate doesn't support the target '" & target & "'")
  config.profile = makeProfile(target)

proc setMaxHttpConns*(n: int) =
  maxConns = n

proc setHttpProxy*(url, auth: string) =
  proxyUrl = url
  proxyAuth = auth

proc headerCb(buf: cstring; size, nmemb: csize_t; ud: pointer): csize_t {.cdecl.} =
  let t = cast[Transfer](ud)
  result = size * nmemb
  var line = newString(int(result))
  if line.len > 0:
    copyMem(addr line[0], buf, line.len)
  line = line.strip()

  if line.startsWith("HTTP/"):
    let parts = line.splitWhitespace()
    t.resp.headers = newHttpHeaders()
    t.headersDone = false
    try: t.resp.code = parseInt(parts[1])
    except ValueError, IndexDefect: t.resp.code = 0
  elif line.len == 0:
    if t.resp.code >= 200:
      t.headersDone = true
      t.dirty = true
  else:
    let i = line.find(':')
    if i > 0:
      t.resp.headers.add(line[0 ..< i].strip(), line[i + 1 .. ^1].strip())

proc writeCb(buf: cstring; size, nmemb: csize_t; ud: pointer): csize_t {.cdecl.} =
  let
    t = cast[Transfer](ud)
    n = int(size * nmemb)
  if t.streaming and t.chunk.len >= maxStreamBuffer:
    t.paused = true
    return writePause
  if n > 0:
    let start = t.chunk.len
    t.chunk.setLen(start + n)
    copyMem(addr t.chunk[start], buf, n)
    t.lastActivity = epochTime()
    t.dirty = true
  result = csize_t(n)

proc wake(t: Transfer) =
  if not t.waiter.isNil and not t.waiter.finished:
    t.waiter.complete()

proc finish(t: Transfer; rc: CURLcode) =
  if t.done: return
  t.done = true
  t.rc = rc
  discard curl_multi_remove_handle(multi, t.easy)
  active.del(t.easy)
  curl_easy_cleanup(t.easy)
  if t.slist != nil:
    curl_slist_free_all(t.slist)
  wake(t)

proc drive() {.async.} =
  var
    running: cint
    pending: cint
    delay = 1
  while active.len > 0:
    discard curl_multi_perform(multi, addr running)

    while true:
      let msg = curl_multi_info_read(multi, addr pending)
      if msg.isNil: break
      if msg.msg == CURLMSG_DONE and msg.easyHandle in active:
        finish(active[msg.easyHandle],
               CURLcode(cast[uint](msg.data) and 0xFFFFFFFF'u))

    var
      progressed = false
      ready, stalled: seq[Transfer]
    let now = epochTime()
    for t in active.values:
      if t.dirty:
        t.dirty = false
        progressed = true
        ready.add t
      elif t.streaming and not t.paused and now - t.lastActivity > streamIdleSecs:
        stalled.add t
    for t in ready: wake(t)
    for t in stalled: finish(t, CURLcode(28))

    if active.len == 0: break
    delay = if progressed: 1 else: min(delay * 2, maxPollMs)
    await sleepAsync(delay)
  driving = false

proc start(meth, url, body: string; headers: HttpHeaders; kind: RequestKind;
           timeoutMs: int; follow, useProxy, fresh, streaming: bool): Transfer =
  if config.isNil:
    raise newException(HttpError, "setImpersonate was not called")
  if multi.isNil:
    multi = curl_multi_init()
    discard curl_multi_setopt(multi, MOPT_PIPELINING, clong(CURLPIPE_MULTIPLEX))
    discard curl_multi_setopt(multi, moptMaxConnects, clong(maxConns))

  var sent: seq[(string, string)]
  if kind == rkXhr:
    if headers.isNil or not headers.hasKey("sec-fetch-user"):
      sent.add ("sec-fetch-user", "")
    sent.add ("upgrade-insecure-requests", "")
    if headers.isNil or not headers.hasKey("cache-control"):
      sent.add ("cache-control", "")
  if not headers.isNil:
    for k, v in headers.pairs:
      sent.add (k, v)

  result = Transfer(easy: curl_easy_init(), payload: body, streaming: streaming,
                    resp: HttpResponse(headers: newHttpHeaders()),
                    lastActivity: epochTime())
  if result.easy.isNil:
    raise newException(HttpError, "curl_easy_init failed")

  let h = result.easy
  result.slist = configureHandle(config, h, meth, url, result.payload, sent,
                                 addr result.sink, timeoutMs,
                                 followRedirects = ord(follow), maxRedirs = 5)

  discard curl_easy_setopt(h, optProtocolsStr, "http,https".cstring)
  discard curl_easy_setopt(h, OPT_CONNECTTIMEOUT_MS, clong(15_000))
  if url.startsWith("http://"):
    discard curl_easy_setopt(h, OPT_HTTP_VERSION, clong(2))
  if meth == "HEAD":
    discard curl_easy_setopt(h, optNoBody, clong(1))
  elif meth == "POST" and body.len == 0:
    discard curl_easy_setopt(h, OPT_POSTFIELDS, result.payload.cstring)
    discard curl_easy_setopt(h, OPT_POSTFIELDSIZE_LARGE, clong(0))
  if fresh:
    discard curl_easy_setopt(h, optFreshConnect, clong(1))

  discard curl_easy_setopt(h, OPT_PROXY,
                           (if useProxy: proxyUrl else: "").cstring)
  if useProxy and proxyUrl.len > 0 and proxyAuth.len > 0:
    discard curl_easy_setopt(h, OPT_PROXYUSERPWD, proxyAuth.cstring)
  discard curl_easy_setopt(h, optSuppressConnectHeaders, clong(1))

  discard curl_easy_setopt(h, OPT_HEADERFUNCTION, headerCb)
  discard curl_easy_setopt(h, OPT_HEADERDATA, cast[pointer](result))
  discard curl_easy_setopt(h, OPT_WRITEFUNCTION, writeCb)
  discard curl_easy_setopt(h, OPT_WRITEDATA, cast[pointer](result))

  active[h] = result
  discard curl_multi_add_handle(multi, h)
  if not driving:
    driving = true
    asyncCheck drive()

proc wait(t: Transfer) {.async.} =
  t.waiter = newFuture[void]("http_client.wait")
  await t.waiter

proc check(t: Transfer) =
  if t.done and not t.rc.curlOk:
    raise newException(HttpError, "request failed: " & t.rc.errStr)

proc httpRequest*(url: string; meth = "GET"; body = "";
                  headers: HttpHeaders = nil; kind = rkXhr;
                  timeoutMs = 30_000; follow = true; useProxy = false;
                  fresh = false): Future[HttpResponse] {.async.} =
  let t = start(meth, url, body, headers, kind, timeoutMs, follow, useProxy,
                fresh, streaming = false)
  while not t.done:
    await t.wait()
  t.check()
  t.resp.body = move t.chunk
  return t.resp

proc openStream*(url: string; headers: HttpHeaders = nil): HttpStream =
  HttpStream(transfer: start("GET", url, "", headers, rkXhr, timeoutMs = 0,
                             follow = false, useProxy = false, fresh = false,
                             streaming = true))

proc response*(s: HttpStream): Future[HttpResponse] {.async.} =
  let t = s.transfer
  while not (t.headersDone or t.done):
    await t.wait()
  t.check()
  return t.resp

proc read*(s: HttpStream): Future[(bool, string)] {.async.} =
  let t = s.transfer
  while t.chunk.len == 0 and not t.done:
    await t.wait()
  if t.chunk.len == 0:
    t.check()
    return (false, "")
  let data = move t.chunk
  t.chunk = ""
  if t.paused and not t.done:
    t.paused = false
    t.lastActivity = epochTime()
    discard curl_easy_pause(t.easy, 0)
  return (true, data)

proc close*(s: HttpStream) =
  finish(s.transfer, CURLcode(42))

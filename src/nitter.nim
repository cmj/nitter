# SPDX-License-Identifier: AGPL-3.0-only
import asyncdispatch, strformat, logging
from net import Port
from htmlgen import a
from os import getEnv, normalizedPath

import jester

import types, config, prefs, formatters, redis_cache, http_client, auth, apiutils, trends
import views/[general, about]
import views/trends as trendsView
import routes/[
  preferences, timeline, status, media, search, rss, list, community, debug,
  unsupported, embed, resolver, broadcast, space, article, trending, router_utils]

const instancesUrl = "https://github.com/zedeus/nitter/wiki/Instances"
const issuesUrl = "https://github.com/zedeus/nitter/issues"

let
  configPath = getEnv("NITTER_CONF_FILE", "./nitter.conf")
  (cfg, fullCfg) = getConfig(configPath)

  sessionsPath = getEnv("NITTER_SESSIONS_FILE", "./sessions.jsonl")

if cfg.guestAuth:
  setGuestAuth(true, cfg.guestPoolSize)
else:
  initSessionPool(cfg, sessionsPath)

setShowRetweetTime(cfg.showRetweetTime)
setSearchTimeline(cfg.enableSearchTimeline)
setDefaultSearchTab(cfg.defaultSearchTab)
setEnableTranslation(cfg.enableTranslation)
if cfg.onDemandTranslation and cfg.guestAuth:
  echo "[translation] onDemandTranslation needs cookie sessions, ignoring it because guestAuth is enabled"
setOnDemandTranslation(cfg.onDemandTranslation and cfg.enableTranslation and not cfg.guestAuth,
                    cfg.onDemandTranslationLang)

if not cfg.enableDebug:
  # Silence Jester's query warning
  addHandler(newConsoleLogger())
  setLogFilter(lvlError)

stdout.write &"Starting Nitter at {getUrlPrefix(cfg)}\n"
stdout.flushFile

updateDefaultPrefs(fullCfg)
setCacheTimes(cfg)
setHmacKey(cfg.hmacKey)
if cfg.hmacKey.len == 0 or cfg.hmacKey == "secretkey":
  stderr.write "WARNING: insecure default 'hmacKey' in nitter.conf; " &
    "set a unique random value to stop media URL signatures being forgeable.\n"
  stderr.flushFile
setProxyEncoding(cfg.base64Media)
setImpersonate(cfg.impersonate)
setMaxHttpConns(cfg.httpMaxConns)
setHttpProxy(cfg.proxy, cfg.proxyAuth)
setApiProxy(cfg.apiProxy)
setDisableTid(cfg.disableTid)
setMaxConcurrentReqs(cfg.maxConcurrentReqs)
setMaxRetries(cfg.maxRetries)
setRetryDelayMs(cfg.retryDelayMs)
setTrendsCacheMinutes(cfg.trendsCacheMinutes)
initAboutPage(cfg.staticDir)

waitFor initRedisPool(cfg)
stdout.write &"Connected to Redis at {cfg.redisHost}:{cfg.redisPort}\n"
stdout.flushFile

createArticleRouter(cfg)
createUnsupportedRouter(cfg)
createResolverRouter(cfg)
createPrefRouter(cfg)
createTimelineRouter(cfg)
createListRouter(cfg)
createCommunityRouter(cfg)
createTrendingRouter(cfg)
createStatusRouter(cfg)
createSearchRouter(cfg)
createMediaRouter(cfg)
createEmbedRouter(cfg)
createRssRouter(cfg)
createBroadcastRouter(cfg)
createSpaceRouter(cfg)
createDebugRouter(cfg)

settings:
  port = Port(cfg.port)
  staticDir = normalizedPath(cfg.staticDir)
  bindAddr = cfg.address
  reusePort = true
  maxBody = 64 * 1024

routes:
  before:
    # Reject malformed paths
    if request.path.len == 0 or request.path[0] != '/':
      halt Http400

    # skip all file URLs (except Twitter widget compatibility)
    cond "." notin request.path or request.path == "/embed/Tweet.html"
    applyUrlPrefs()

  get "/":
    let search = renderSearch()
    let body =
      if cfg.enableTrends and cfg.enableTrendsHomepage:
        let
          tab1 = await getTrends(cfg.trendsTab1Woeid, cfg.trendsMaxItems)
          tab2 = await getTrends(cfg.trendsTab2Woeid, cfg.trendsMaxItems)
        trendsView.renderHomeBody(cfg.trendsTab1Name, tab1,
                                   cfg.trendsTab2Name, tab2, search)
      else:
        search
    resp renderMain(body, request, cfg, requestPrefs())

  get "/about":
    resp renderMain(renderAbout(), request, cfg, requestPrefs())

  get "/explore":
    redirect("/about")

  get "/i/trends":
    if not cfg.enableTrends:
      resp Http404, showError("Trends are disabled", cfg)
    let
      tab = if @"tab" == "news": "news" elif @"tab" == "2": "2" else: "1"
      sort = parseStorySort(@"sort")
    var
      trendList: seq[Trend]
      stories: StoryPage
    if tab == "news":
      let cursor = getCursor()
      if cursor.len > 0:
        try:
          stories = await getStoriesPage(cursor)
        except CatchableError:
          discard
      else:
        stories = await getCachedStories(cfg.trendsCacheMinutes)
      stories.stories = sortStories(stories.stories, sort)
    elif tab == "2":
      trendList = await getTrends(cfg.trendsTab2Woeid, cfg.trendsMaxItems)
    else:
      trendList = await getTrends(cfg.trendsTab1Woeid, cfg.trendsMaxItems)
    resp renderMain(trendsView.renderTrendsPage(tab, cfg.trendsTab1Name,
                                                 cfg.trendsTab2Name,
                                                 trendList, stories, sort),
                    request, cfg, requestPrefs(), titleText="Trending")

  get "/help":
    redirect("/about")

  get "/i/redirect":
    let url = decodeUrl(@"url")
    if url.len == 0: resp Http404
    redirect(replaceUrls(url, requestPrefs()))

  error Http404:
    resp Http404, showError("Page not found", cfg)

  error InternalError:
    echo error.exc.name, ": ", error.exc.msg
    const link = a("open a GitHub issue", href = issuesUrl)
    resp Http500, showError(
      &"An error occurred, please {link} with the URL you tried to visit.", cfg)

  error BadClientError:
    echo error.exc.name, ": ", error.exc.msg
    resp Http500, showError("Network error occurred, please try again.", cfg)

  error RateLimitError:
    const link = a("another instance", href = instancesUrl)
    resp Http429, showError(
      &"Instance has been rate limited.<br>Use {link} or try again later.", cfg)

  error NoSessionsError:
    const link = a("another instance", href = instancesUrl)
    resp Http429, showError(
      &"Instance has no auth tokens, or is fully rate limited.<br>Use {link} or try again later.", cfg)

  extend articleRoute, ""
  extend rss, ""
  extend status, ""
  extend search, ""
  extend timeline, ""
  extend media, ""
  extend list, ""
  extend community, ""
  extend trending, ""
  extend preferences, ""
  extend resolver, ""
  extend embed, ""
  extend broadcastRoute, ""
  extend spaceRoute, ""
  extend debug, ""
  extend unsupported, ""

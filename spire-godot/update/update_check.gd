extends Node

# docs/spec/update-check.md「网络入口」「补丁下载」: the only network entry of the update module.
# One check issues at most two HTTPS GETs (the manifest, then its ".sig"), never retries, never
# follows a redirect, never writes disk and never sends an identifier. A patch download is a
# separate GET stream whose bytes flow only into Store.staging_path; this node never deletes or
# renames anything itself (Store.clear_staging and Store.commit_patch do). The check judgement is
# UpdateManifest.evaluate; this node owns configuration, transport and result plumbing only.

const Manifest=preload("res://update/update_manifest.gd")
const Keys=preload("res://update/update_keys.gd")
const Store=preload("res://update/update_store.gd")
# The body cap and the https requirement have one declaration each, both in the judgement
# module: the transport must not carry a second copy that can drift from what evaluate accepts.
const MAX_BYTES=Manifest.MAX_BYTES
const TIMEOUT_SECONDS=10
const SIGNATURE_SUFFIX=".sig"
const URL_PREFIX=Manifest.HTTPS

signal checked(offer)
# Emitted once per download state transition; progress has its own signal.
signal download_changed(download)
# Only while downloading, every DOWNLOAD_TICK_SECONDS.
signal download_progress(received, total)

# Only a mirror response may redirect, at most this many hops, each to an https:// address.
const MAX_REDIRECTS=3
const DOWNLOAD_TICK_SECONDS=0.25
# No total time limit: a source that delivers no new byte for this long has failed.
const STALL_SECONDS=30.0
const DOWNLOAD_FAILURES=["network","http","size","hash","redirect","redirect_insecure","redirect_missing","storage","cancelled"]
const REDIRECT_STATUSES=[301,302,303,307,308]

var host
# The key table is a field so a probe or a suite can verify a manifest with its own key. The
# shipped default is the only table a player session uses; its entries are the published release keys.
var keys: Dictionary=Keys.KEYS
# Test/probe seam with the same shape as ui/feedback_report.gd::transport: a valid Callable
# replaces HTTPRequest and returns OK; the stand-in answers by calling deliver(), so the
# production and the stand-in path share one result entry.
var transport: Callable
var request: HTTPRequest
# The patch download transport: a second node, so a download never shares state with a check.
var download_request: HTTPRequest
# Test seam, (url: String, file: String, limit: int) -> int: a valid Callable replaces
# download_request and returns OK; the stand-in writes the bytes to `file` and answers through
# deliver_download. A separate seam from `transport`, whose shape stays (url, method).
var download_transport: Callable
# Test seam, () -> int: bytes received so far; empty means download_request's own counter.
var download_meter: Callable
# Read-only projection, rewritten only by _set_download. state: idle|downloading|ready|failed;
# source: ""|url|mirror; reason: one of DOWNLOAD_FAILURES while failed, else ""; attempts: one
# {source, reason} per source that failed, in order.
var download={"state":"idle","patch":{},"source":"","reason":"","attempts":[]}
# The install identity source (update_store.gd). A player session builds the default store on
# demand; a harness (--script) never does, so an injected store is the only way to give a
# harness run an identity.
var store=null
var busy=false
# GETs issued by the current (or last) check; the contract allows at most two.
var requests=0
var offer={"kind":"none","reason":"idle"}
var _manifest=PackedByteArray()
var _stage=""
var _hops=0
# Set by any failure or cancel: the rest of this run no longer starts a download by itself.
var _auto_suppressed=false
var _received_last=0
var _stalled=0.0
var _ticker: Timer
# Test seam: null keeps the real session judgement (scripted_run); a bool replaces it, so a suite
# can stand as a player session (false) to exercise the auto_allowed gates it otherwise never reaches.
var scripted_override=null

func _ready() -> void:
 request=HTTPRequest.new()
 request.timeout=TIMEOUT_SECONDS
 request.max_redirects=0
 request.body_size_limit=MAX_BYTES
 add_child(request)
 request.request_completed.connect(deliver)
 download_request=HTTPRequest.new()
 download_request.max_redirects=0
 download_request.accept_gzip=false
 download_request.use_threads=true
 add_child(download_request)
 download_request.request_completed.connect(_download_completed)
 _ticker=Timer.new()
 _ticker.wait_time=DOWNLOAD_TICK_SECONDS
 add_child(_ticker)
 _ticker.timeout.connect(_poll_progress)

# docs/spec/update-check.md「配置」: the single read point for the [update] section.
static func manifest_url() -> String:
 return str(ProjectSettings.get_setting("update/manifest_url","")).strip_edges()

# The check covers Windows and Android. An uncovered platform has no key and yields none, which
# is the same answer a missing platform entry gives.
static func platform_key() -> String:
 if OS.has_feature("android"): return "android"
 if OS.get_name()=="Windows": return "windows-x64"
 return ""

# A player session is an engine run that boots the shipped main scene. A run started with
# --script is a harness, a probe or a tool: it stays offline and starts check() itself.
static func scripted_run() -> bool:
 return Store.scripted_run()

# The automatic start is a player-session decision: the run must be a player session, the
# factory default and the saved player preference must allow it, and the URL must be HTTPS.
# check() itself is the manual entry and never consults the switch.
func auto_allowed() -> bool:
 if (scripted_run() if scripted_override==null else bool(scripted_override)): return false
 if not bool(ProjectSettings.get_setting("update/check_on_start",true)): return false
 if is_instance_valid(host) and host.display_settings!=null and not host.display_settings.update_check_enabled: return false
 return not _secure_url().is_empty()

# The automatic download is a second, independent decision: this run must not have failed or
# cancelled a download, and the player's setting must be on. Without a host there is no setting.
func auto_download_allowed() -> bool:
 if _auto_suppressed: return false
 if not is_instance_valid(host) or host.display_settings==null: return false
 var setting=host.display_settings.get("update_auto_download")
 return setting is bool and setting

# The one https predicate: the startup gate and the network entry both read it, so a plain-http
# configuration can neither start automatically nor be requested. An unusable URL answers "".
static func _secure_url() -> String:
 var url=manifest_url()
 return url if url.begins_with(URL_PREFIX) else ""

# The only network entry. A finished check always ends in exactly one checked(offer) emission.
func check() -> void:
 if busy: return
 var url=_secure_url()
 if url.is_empty():
  _finish(Manifest.none("url"));return
 busy=true
 requests=0
 _manifest=PackedByteArray()
 _stage="manifest"
 offer={"kind":"none","reason":"idle"}
 if _send(url)!=OK: _fail("network")

func _send(url: String) -> int:
 requests+=1
 if transport.is_valid(): return transport.call(url,HTTPClient.METHOD_GET)
 return request.request(url,PackedStringArray(),HTTPClient.METHOD_GET)

# The single result entry: HTTPRequest completion and the transport stand-in both land here.
# Failure is silent by contract — no popup, no retry, no second request.
func deliver(result: int, status: int, _headers: PackedStringArray, body: PackedByteArray) -> void:
 if not busy: return
 if result==HTTPRequest.RESULT_SUCCESS and status==200:
  if _stage=="manifest":
   _manifest=body
   _stage="signature"
   if _send(manifest_url()+SIGNATURE_SUFFIX)!=OK: _fail("network")
   return
  _finish(Manifest.evaluate(_manifest,body,keys,Store.effective_version(),platform_key(),_identity()))
  return
 _fail("network" if result!=HTTPRequest.RESULT_SUCCESS else "http")

# What a patch must match to apply to this install: the injected store's, else the player
# session's own. Outside a player session (a --script harness, a platform without patch mounting)
# there is no identity and no store is built, so no patch is matched there.
func _identity() -> Dictionary:
 var held=_store()
 return {} if held==null else held.identity()

# The install's store: the injected one, else the player session's own, else none.
func _store():
 if store!=null: return store
 if not Store.player_session(): return null
 return Store.new()

func _fail(reason: String) -> void:
 _finish(Manifest.none(reason))

func _finish(result: Dictionary) -> void:
 busy=false
 _stage=""
 _manifest=PackedByteArray()
 offer=result
 # A rejected or not-newer answer is silent for the player; --verbose keeps it diagnosable.
 print_verbose("update check: "+("none reason="+String(result.get("reason","")) if result.get("kind","")=="none" else "notice version="+String(result.get("version",""))))
 # The patch download starts before the answer is published, so a listener already sees it running.
 if String(result.get("kind",""))=="notice" and result.has("patch") and auto_download_allowed(): download_patch(result.patch)
 checked.emit(offer)

# ---- patch download -------------------------------------------------------------------

# Starts downloading `patch` (offer.patch). Ignored while a download runs or when this patch is
# already ready. The main link is tried first; any failure but "storage" retries once on the mirror.
func download_patch(patch: Dictionary) -> void:
 if String(download.state)=="downloading": return
 var to=String(patch.get("to",""))
 if String(download.state)=="ready" and String(download.patch.get("to",""))==to: return
 var held=_store()
 var bytes=int(patch.get("bytes",0))
 if held==null or bytes<=0 or held.staging_path(to).is_empty():
  _auto_suppressed=true
  _set_download({"state":"failed","patch":patch.duplicate(),"source":"","reason":"storage","attempts":[]})
  return
 if _staged(held,patch):
  _set_download({"state":"ready","patch":patch.duplicate(),"source":"","reason":"","attempts":[]})
  return
 held.clear_staging()
 _hops=0
 _set_download({"state":"downloading","patch":patch.duplicate(),"source":"url","reason":"","attempts":[]})
 _begin_request(String(patch.get("url","")))

# The pending entry is exactly this patch and its pack verifies: nothing to fetch.
static func _staged(held, patch: Dictionary) -> bool:
 var pending=held.load_state().pending
 var to=String(patch.get("to",""))
 if pending.is_empty() or String(pending.to)!=to or int(pending.bytes)!=int(patch.get("bytes",0)) or String(pending.sha256)!=String(patch.get("sha256","")): return false
 return Manifest.verify_patch_file(held.patch_path(to),int(pending.bytes),String(pending.sha256))

# Stops the running download: the partial file goes, nothing is retried on the mirror, and the
# rest of this run does not start another one by itself.
func cancel_download() -> void:
 if String(download.state)!="downloading": return
 _abort_request()
 _auto_suppressed=true
 var held=_store()
 if held!=null: held.clear_staging()
 var attempts=download.attempts.duplicate(true)
 attempts.append({"source":String(download.source),"reason":"cancelled"})
 _set_download({"state":"failed","reason":"cancelled","attempts":attempts})

# The single download result entry: the engine node and the stand-in both land here. A result that
# arrives while no download runs (a late one after cancel) is ignored.
func deliver_download(result: int, status: int, headers: PackedStringArray) -> void:
 if String(download.state)!="downloading": return
 var patch=download.patch
 if result==HTTPRequest.RESULT_SUCCESS and status==200:
  var held=_store()
  var outcome="storage" if held==null else String(held.commit_patch(String(patch.get("to","")),int(patch.get("bytes",0)),String(patch.get("sha256",""))))
  if outcome.is_empty(): _set_download({"state":"ready","reason":""})
  else: _source_failed(outcome)
  return
 if result==HTTPRequest.RESULT_REDIRECT_LIMIT_REACHED or (result==HTTPRequest.RESULT_SUCCESS and status in REDIRECT_STATUSES):
  _redirected(headers)
  return
 if result==HTTPRequest.RESULT_SUCCESS: _source_failed("http")
 elif result==HTTPRequest.RESULT_BODY_SIZE_LIMIT_EXCEEDED: _source_failed("size")
 elif result==HTTPRequest.RESULT_DOWNLOAD_FILE_CANT_OPEN or result==HTTPRequest.RESULT_DOWNLOAD_FILE_WRITE_ERROR: _source_failed("storage")
 else: _source_failed("network")

# The main link never redirects (it is a direct bucket URL); the mirror may, through the one
# validated follow below.
func _redirected(headers: PackedStringArray) -> void:
 if String(download.source)!="mirror":
  _source_failed("redirect")
  return
 var next=_redirect_target(headers,_hops)
 if next.has("reason"):
  _source_failed(String(next.reason))
  return
 var held=_store()
 if held!=null: held.clear_staging()
 _hops+=1
 _begin_request(String(next.url))

# The only reader of a response's Location header: {"url"} to follow, or {"reason"} to fail. The
# header name is case-insensitive and the value is trimmed; only an absolute https:// address is
# followed, and only while fewer than MAX_REDIRECTS hops were taken.
static func _redirect_target(headers: PackedStringArray, followed: int) -> Dictionary:
 var location=""
 for header in headers:
  var colon=String(header).find(":")
  if colon>0 and String(header).substr(0,colon).strip_edges().to_lower()=="location":
   location=String(header).substr(colon+1).strip_edges()
   break
 if location.is_empty(): return {"reason":"redirect_missing"}
 if not location.begins_with(URL_PREFIX): return {"reason":"redirect_insecure"}
 if followed>=MAX_REDIRECTS: return {"reason":"redirect"}
 return {"url":location}

# The current source failed: its partial file goes. The main link falls back to the mirror once
# (unless the cause is local storage, which another source cannot fix); anything else ends the
# download as failed.
func _source_failed(reason: String) -> void:
 var held=_store()
 if held!=null: held.clear_staging()
 var attempts=download.attempts.duplicate(true)
 attempts.append({"source":String(download.source),"reason":reason})
 if String(download.source)=="url" and reason!="storage":
  _hops=0
  _set_download({"source":"mirror","attempts":attempts})
  _begin_request(String(download.patch.get("mirror","")))
  return
 _auto_suppressed=true
 _set_download({"state":"failed","reason":reason,"attempts":attempts})

func _begin_request(url: String) -> void:
 _received_last=0
 _stalled=0.0
 if _send_download(url)!=OK: _source_failed("network")

# Issues one download GET: no redirect following, at most the declared size, streamed into the
# store's part file. No request header is sent (same plain-text rule as the check).
func _send_download(url: String) -> int:
 var held=_store()
 var file="" if held==null else String(held.staging_path(String(download.patch.get("to",""))))
 # download_patch judged the path once; a staging directory that became unusable since is a local
 # storage failure, not a reason to receive the body in memory (and it never changes the source).
 # Invariant: returning OK means this function already finished the attempt (the failure is
 # reported above), so the caller _begin_request must not add a "network" failure on top.
 if file.is_empty():
  _source_failed("storage")
  return OK
 var limit=int(download.patch.get("bytes",0))
 if download_transport.is_valid(): return download_transport.call(url,file,limit)
 if download_request==null: return ERR_UNCONFIGURED
 download_request.download_file=file
 download_request.body_size_limit=limit
 return download_request.request(url,PackedStringArray(),HTTPClient.METHOD_GET)

func _download_completed(result: int, status: int, headers: PackedStringArray, _body: PackedByteArray) -> void:
 deliver_download(result,status,headers)

func _abort_request() -> void:
 if download_request!=null: download_request.cancel_request()

func _received() -> int:
 if download_meter.is_valid(): return int(download_meter.call())
 return download_request.get_downloaded_bytes() if download_request!=null else 0

# One progress tick: publish the byte count and detect a stalled source.
func _poll_progress() -> void:
 if String(download.state)!="downloading": return
 var received=_received()
 if received>_received_last:
  _received_last=received
  _stalled=0.0
 else:
  _stalled+=DOWNLOAD_TICK_SECONDS
 download_progress.emit(received,int(download.patch.get("bytes",0)))
 if _stalled>=STALL_SECONDS:
  _abort_request()
  _source_failed("network")

# The only writer of `download`; the ticker runs exactly while a download does.
func _set_download(fields: Dictionary) -> void:
 var next=download.duplicate(true)
 for key in fields: next[key]=fields[key]
 download=next
 if _ticker!=null and _ticker.is_inside_tree():
  if String(download.state)=="downloading":
   if _ticker.is_stopped(): _ticker.start()
  else: _ticker.stop()
 download_changed.emit(download)

# The only judgement of which home-screen notice phase applies: downloading and ready win over
# the offer; a failure counts only for the patch the offer still carries.
static func notice_phase(offer: Dictionary, download_state: Dictionary) -> String:
 var state=String(download_state.get("state","idle"))
 if state=="downloading" or state=="ready": return state
 if String(offer.get("kind",""))!="notice": return "none"
 var patch=offer.get("patch",{})
 if not patch is Dictionary or patch.is_empty(): return "full"
 if state=="failed" and String(download_state.get("patch",{}).get("to",""))==String(patch.get("to","")): return "failed"
 return "available"

extends RefCounted

# docs/spec/update-check.md「界面判据」: the home notice, both jump buttons and the startup
# switch are driven through the production main.tscn. The suite installs the transport
# stand-in and its own key before the scene enters the tree; the judgement stays in
# UpdateManifest (tests/update_cases.gd), this file only asserts what the player sees.
#
# A scripted harness never auto-checks (update/update_check.gd::auto_allowed), so the suite
# calls check() itself — the same entry the deferred startup call uses in a player session.

const Cases=preload("res://tests/update_cases.gd")
const Palette=preload("res://ui/visual_theme.gd")
const Click=preload("res://tests/interface_ui_cases.gd")
# The static configuration reader is called through the class, not an instance.
const Check=preload("res://update/update_check.gd")
const RunningStore=preload("res://update/update_store.gd")

static func run(t) -> void:
 await startup_offer_renders_notice(t)
 await startup_offline_is_silent(t)
 await startup_bad_signature_is_silent(t)
 await toggle_off_skips_startup(t)
 await check_in_flight_keeps_home_interactive(t)
 await transport_failures_are_silent(t)
 await check_in_flight_ignores_second_call(t)
 await empty_manifest_url_sends_no_request(t)
 await host_free_releases_unparented_check(t)
 await mounted_version_reaches_title_and_report(t)
 await unmounted_patch_reports_baseline(t)
 await start_marks_boot_succeeded(t)
 await patch_offer_auto_downloads_on_start(t)
 await download_progress_updates_in_place(t)
 await patch_offer_waits_when_auto_off(t)
 await install_now_starts_download(t)
 await cancel_offers_retry_and_web(t)
 await ready_offers_restart_and_later(t)
 await restart_launches_then_quits(t)
 await later_hides_notice_for_session(t)
 await both_sources_failed_shows_reason(t)
 await retry_restarts_from_main(t)
 await web_download_opens_full_page(t)
 await full_notice_single_button_when_same_link(t)
 await auto_download_toggle_persists(t)
 await startup_gate_follows_player_switch(t)
 await stall_ticker_runs_only_while_downloading(t)

# ---- fixtures -------------------------------------------------------------------------

# One harness shape for every case: request log, launch recorder, the stand-in answer and the
# key table that verifies it. "response" is either a served manifest or {"failure": result}.
static func harness(served: Dictionary, prefs: String="") -> Dictionary:
 var options={"calls":[],"opened":[],"downloads":[],"dl_steps":[],"meter":0,"response":served,"keys":served.get("keys",{})}
 if not prefs.is_empty(): options["prefs"]=prefs
 return options

# The notice prints the fixture size in MB; the expected text derives from the same fixture
# constant the manifest is built with, so the expectation cannot drift from the fixture.
static func size_text() -> String:
 return "%.1f" % (float(Cases.SIZE)/1048576.0)

# The running build's version comes from the production reader (Store.effective_version), and the
# "newer" version is derived from it by appending a ".1" segment: UpdateManifest.compare treats
# a missing segment as numeric 0, so the extra non-zero numeric segment always ranks higher,
# whatever the build number is, including a text last segment such as "0.18.3.fix". A literal
# would stop being an update the day the project version is bumped upstream, and the notice
# cases would fail without any product defect.
static func newer_version() -> String:
 return RunningStore.effective_version()+".1"

static func signed(version: String, other_signature: bool=false, overrides: Dictionary={}) -> Dictionary:
 var pair=Cases.keypair()
 var body=Cases.bytes_of(Cases.document(version,overrides))
 var payload="another manifest".to_utf8_buffer() if other_signature else body
 return {"manifest":body,"signature":Cases.signature_of(payload,pair),"keys":{"k1":Cases.verifier_pem(pair)}}

# The stand-in answers the two GETs and reads options.response on every call, so one boot can
# serve a second answer after the player asks again.
static func stand_in(ui, options: Dictionary) -> Callable:
 return func(url: String, _method: int) -> int:
  options.calls.append(url)
  var response=options.get("response",{})
  if response.has("failure"):
   ui.update_check.deliver(int(response.failure),0,PackedStringArray(),PackedByteArray())
  elif url.ends_with(".sig"):
   ui.update_check.deliver(HTTPRequest.RESULT_SUCCESS,int(response.get("status",200)),PackedStringArray(),response.get("signature",PackedByteArray()))
  else:
   ui.update_check.deliver(HTTPRequest.RESULT_SUCCESS,int(response.get("status",200)),PackedStringArray(),response.get("manifest",PackedByteArray()))
  return OK

# The download stand-in (update_check.gd::download_transport): records each request, plays the next
# scripted step and holds the request in flight when no step is left, so a case can look at the
# downloading phase. A step writes its bytes to the requested file before answering.
static func download_stand_in(ui, options: Dictionary) -> Callable:
 return func(url: String, file: String, limit: int) -> int:
  options.downloads.append({"url":url,"file":file,"limit":limit})
  var step=options.dl_steps.pop_front() if not options.dl_steps.is_empty() else {"hold":true}
  if step.has("write"): Cases.write_bytes(file,step.write)
  if not bool(step.get("hold",false)): ui.update_check.deliver_download(int(step.get("result",HTTPRequest.RESULT_SUCCESS)),int(step.get("status",200)),step.get("headers",PackedStringArray()))
  return OK

static func boot(t, options: Dictionary) -> Control:
 var old=t.ui
 if is_instance_valid(old):
  t.root.remove_child(old);old.queue_free()
 var ui=load("res://main.tscn").instantiate()
 # The harness never touches the real user:// save store; the settings store keeps its own
 # temp path and is switched on by the case that needs to write (see toggle_off_skips_startup).
 ui.persistence_enabled=false
 ui.feedback_duration=0.04
 ui.game_factory=preload("res://tests/game_fixture.gd")
 ui.game=ui.game_factory.new()
 ui.display_settings.path=String(options.get("prefs",Cases.prefs_path()))
 ui.display_settings.first_battle_tutorial_seen=true
 ui.open_url=func(url): options.opened.append(url)
 ui.update_check.keys=options.get("keys",{})
 ui.update_check.transport=stand_in(ui,options)
 ui.update_check.download_transport=download_stand_in(ui,options)
 ui.update_check.download_meter=func() -> int: return int(options.get("meter",0))
 # A patch case gives the check its own store under res://build/, so the identity matches the
 # patch entry and the pack lands there; every other case keeps the scripted run's empty store.
 if options.has("patch_store"): ui.update_check.store=options.patch_store
 # A case that asserts the startup proof injects its own store; every other case keeps the
 # default, which a scripted run never writes (ui/main.gd only builds it in a player session).
 if options.has("store"): ui.update_store=options.store
 options["state"]=JSON.stringify(ui.game.state)
 t.ui=ui
 t.root.add_child(ui)
 await t.frames()
 return ui

static func open_options(t, ui) -> void:
 await Click.press(t,"HomeOptions")
 await t.frames()
 var scroll=ui.find_child("DisplayOptionsScroll",true,false)
 if scroll!=null:
  scroll.scroll_vertical=100000
  await t.frames(3)

# ---- 主页提示 -------------------------------------------------------------------------

static func startup_offer_renders_notice(t) -> void:
 var served=signed(newer_version())
 var options=harness(served)
 var ui=await boot(t,options)
 t.check(not ui.update_check.auto_allowed(),"UPDATE startup_offer_renders_notice: a scripted harness never auto-checks, so suites stay offline")
 ui.update_check.check()
 await t.frames()
 t.check(options.calls.size()==2 and String(options.calls[0]).ends_with("manifest.json") and String(options.calls[1]).ends_with(".sig"),"UPDATE startup_offer_renders_notice: one check reads the manifest then its signature: "+str(options.calls))
 t.check(JSON.stringify(ui.game.state)==String(options.state),"UPDATE startup_offer_renders_notice: the check never touches the run state")
 var notice=ui.find_child("HomeUpdateNotice",true,false)
 t.check(notice!=null and notice.is_visible_in_tree(),"UPDATE startup_offer_renders_notice: a verified newer version shows the home notice")
 if notice==null: return
 var text=t.visible_text(notice)
 t.check(text.contains(newer_version()) and text.contains(size_text()),"UPDATE startup_offer_renders_notice: the notice names the version and the rounded size: "+text)
 var title=notice.get_child(0).get_child(0)
 t.check(title!=null and title.get_theme_color("font_color")==Palette.GOLD,"UPDATE startup_offer_renders_notice: the notice title is styled from the shared palette")
 var download=ui.find_child("HomeUpdateDownload",true,false)
 var mirror=ui.find_child("HomeUpdateMirror",true,false)
 t.check(download!=null and mirror!=null and download.is_visible_in_tree() and mirror.is_visible_in_tree(),"UPDATE startup_offer_renders_notice: both jump buttons are visible")
 await Click.press(t,"HomeUpdateDownload")
 await Click.press(t,"HomeUpdateMirror")
 t.check(options.opened.size()==2 and String(options.opened[0])==Cases.URL and String(options.opened[1])==Cases.MIRROR,"UPDATE startup_offer_renders_notice: each button opens its own signed link: "+str(options.opened))
 var home=ui.find_child("GameHome",true,false)
 var title_area=home.get_children().filter(func(node):return node is Control and node.position.x<1000)
 t.check(title_area.size()==4 and not home.get_children().has(notice),"UPDATE startup_offer_renders_notice: the notice stays outside the four-child home title area")
 var save_notice=ui.find_child("HomeSettingsSaveNotice",true,false)
 t.check(notice.get_global_rect().end.y<=save_notice.get_global_rect().position.y,"UPDATE startup_offer_renders_notice: the notice does not overlap the settings notice")

static func startup_offline_is_silent(t) -> void:
 var options=harness({"failure":HTTPRequest.RESULT_TIMEOUT})
 var ui=await boot(t,options)
 ui.update_check.check()
 await t.frames()
 t.check(options.calls.size()==1,"UPDATE startup_offline_is_silent: a timeout stays one request and never retries: "+str(options.calls))
 t.check(String(ui.update_check.offer.get("reason",""))=="network" and not ui.update_check.busy,"UPDATE startup_offline_is_silent: the answer is a silent network rejection: "+str(ui.update_check.offer))
 t.check(ui.find_child("HomeUpdateNotice",true,false)==null,"UPDATE startup_offline_is_silent: no notice, no popup: ")
 t.check(ui.find_child("GameHome",true,false)!=null and ui.find_child("HomeContinue",true,false)!=null,"UPDATE startup_offline_is_silent: the home page stays interactive")

static func startup_bad_signature_is_silent(t) -> void:
 var served=signed(newer_version(),true)
 var options=harness(served)
 var ui=await boot(t,options)
 ui.update_check.check()
 await t.frames()
 t.check(options.calls.size()==2,"UPDATE startup_bad_signature_is_silent: a tampered manifest still completes both reads: "+str(options.calls))
 t.check(String(ui.update_check.offer.get("reason",""))=="signature","UPDATE startup_bad_signature_is_silent: the answer is a signature rejection: "+str(ui.update_check.offer))
 t.check(ui.find_child("HomeUpdateNotice",true,false)==null,"UPDATE startup_bad_signature_is_silent: a forged manifest never reaches the player")

# ---- 开关与手动检查 -------------------------------------------------------------------

static func toggle_off_skips_startup(t) -> void:
 var prefs=Cases.prefs_path()
 var served=signed(newer_version())
 var options=harness(served,prefs)
 var ui=await boot(t,options)
 # The harness keeps main's save persistence off; the settings store is the only writer and
 # its file is the temp path above, so the switch exercises the one production store.
 ui.display_settings.persistence_enabled=true
 t.check(ui.display_settings.update_check_enabled,"UPDATE toggle_off_skips_startup: the startup check is on by default")
 await open_options(t,ui)
 var toggle=ui.find_child("UpdateCheckEnabled",true,false)
 t.check(toggle!=null and toggle.is_visible_in_tree() and toggle.button_pressed,"UPDATE toggle_off_skips_startup: the display tab shows the switch on")
 t.check(ui.find_child("UpdateCheckNow",true,false)!=null,"UPDATE toggle_off_skips_startup: the manual check button sits next to the switch")
 await Click.press(t,"UpdateCheckEnabled")
 t.check(not ui.display_settings.update_check_enabled,"UPDATE toggle_off_skips_startup: pressing the switch turns the startup check off")
 var config=ConfigFile.new()
 t.check(config.load(prefs)==OK and config.get_value("update","check_on_start",true)==false,"UPDATE toggle_off_skips_startup: the choice is saved in the existing settings file")
 options.calls=[]
 # The next launch serves a manifest with a patch for this baseline and keeps the automatic
 # download on: the disabled startup check must still send and download nothing.
 var patched=patch_options("toggle-off")
 options["response"]=patched.response
 options["keys"]=patched.keys
 options["patch_store"]=patched.patch_store
 var again=await boot(t,options)
 again.display_settings.initialize(again.get_window(),true)
 again._start_update_check()
 await t.frames()
 t.check(not again.display_settings.update_check_enabled and again.display_settings.update_auto_download,"UPDATE toggle_off_skips_startup: the saved choice is loaded on the next launch, automatic download still on")
 t.check(options.calls.is_empty() and options.downloads.is_empty() and again.find_child("HomeUpdateNotice",true,false)==null,"UPDATE toggle_off_skips_startup: a disabled startup check sends nothing and downloads nothing: "+str(options.calls)+" "+str(options.downloads))
 await open_options(t,again)
 # A fresh manifest needs its own key: the stand-in answers from the same signed document and
 # an old table would reject the new signature.
 var latest=signed(RunningStore.effective_version())
 options["response"]=latest
 options["keys"]=latest.keys
 again.update_check.keys=latest.keys
 await Click.press(t,"UpdateCheckNow")
 await t.frames()
 t.check(options.calls.size()==2 and String(options.calls[0]).ends_with("manifest.json"),"UPDATE toggle_off_skips_startup: the manual button still checks while the startup check is off: "+str(options.calls))
 var status=again.find_child("UpdateCheckStatus",true,false)
 t.check(status!=null and String(status.text)==again._text("ui.update.latest","已是最新版本。"),"UPDATE toggle_off_skips_startup: the panel reports the latest version instead of a notice: "+str(status.text if status!=null else ""))
 t.check(again.find_child("HomeUpdateNotice",true,false)==null,"UPDATE toggle_off_skips_startup: a same-version answer never shows the home notice")

# ---- 检查进行中的主页与失败静默 ------------------------------------------------

# A transport that records the request and answers nothing: the check stays in flight while the
# case talks to the home page, so any synchronous gate or busy modal would be visible here.
static func held_stand_in(options: Dictionary) -> Callable:
 return func(url: String, _method: int) -> int:
  options.calls.append(url)
  return OK

static func check_in_flight_keeps_home_interactive(t) -> void:
 var options=harness({})
 var ui=await boot(t,options)
 ui.update_check.transport=held_stand_in(options)
 ui.update_check.check()
 await t.frames()
 t.check(ui.update_check.busy and options.calls.size()==1,"UPDATE check_in_flight_keeps_home_interactive: the check is pending with one request held: "+str(options.calls))
 var new_game=ui.find_child("HomeNewGame",true,false)
 t.check(new_game!=null and not new_game.disabled,"UPDATE check_in_flight_keeps_home_interactive: home buttons stay enabled while the check is pending")
 await Click.press(t,"HomeOptions")
 await t.frames()
 var status=ui.find_child("UpdateCheckStatus",true,false)
 t.check(ui.show_options and ui.find_child("UpdateCheckEnabled",true,false)!=null,"UPDATE check_in_flight_keeps_home_interactive: a home button still opens the settings page while the check is pending")
 t.check(status!=null and String(status.text)==ui._text("ui.update.checking","正在检查更新…"),"UPDATE check_in_flight_keeps_home_interactive: the settings panel reports the in-flight state instead of freezing: "+str(status.text if status!=null else ""))
 t.check(options.calls.size()==1,"UPDATE check_in_flight_keeps_home_interactive: the pending check issued no extra request: "+str(options.calls))

static func transport_failures_are_silent(t) -> void:
 for row in [{"failure":HTTPRequest.RESULT_TIMEOUT,"reason":"network"},{"status":404,"reason":"http"},{"status":302,"reason":"http"}]:
  var options=harness(row)
  var ui=await boot(t,options)
  ui.update_check.check()
  await t.frames()
  var label="timeout" if row.has("failure") else ("status "+str(row["status"]))
  t.check(options.calls.size()==1,"UPDATE transport_failures_are_silent: "+label+" ends after one request and never retries: "+str(options.calls))
  t.check(String(ui.update_check.offer.get("reason",""))==String(row["reason"]) and not ui.update_check.busy,"UPDATE transport_failures_are_silent: "+label+" is a silent "+String(row["reason"])+" rejection: "+str(ui.update_check.offer))
  t.check(ui.find_child("HomeUpdateNotice",true,false)==null,"UPDATE transport_failures_are_silent: "+label+" shows no home notice")
  var windows=ui.find_children("*","Window",true,false).filter(func(node):return node.visible)
  var root_popups=t.root.get_children().filter(func(node):return node is PopupPanel or node is AcceptDialog)
  t.check(windows.is_empty() and root_popups.is_empty(),"UPDATE transport_failures_are_silent: "+label+" opens no popup or dialog: "+str(windows.size()+root_popups.size()))
  await t.frames(6)
  t.check(options.calls.size()==1,"UPDATE transport_failures_are_silent: "+label+" stays one request after waiting, no retry: "+str(options.calls))
  await Click.press(t,"HomeOptions")
  await t.frames()
  t.check(ui.show_options,"UPDATE transport_failures_are_silent: the home page stays interactive after "+label)

# ---- re-entry and the empty configuration ---------------------------

# A check in flight owns the single result emission. A second check() while busy
# is ignored -- no request, no checked; the in-flight check emits exactly one checked when
# it completes, and the offer it publishes is the one the first call started.
static func check_in_flight_ignores_second_call(t) -> void:
 var served=signed(newer_version())
 var options=harness(served)
 var ui=await boot(t,options)
 # boot already installed the stand-in that answers; keep it for the resume instead of
 # building a second one, and swap in the held transport only for the first read.
 var answers=ui.update_check.transport
 ui.update_check.transport=held_stand_in(options)
 var emitted=[]
 ui.update_check.checked.connect(func(offer): emitted.append(offer))
 ui.update_check.check()
 await t.frames()
 t.check(ui.update_check.busy and options.calls.size()==1,"UPDATE check_in_flight_ignores_second_call: the first check is pending after one request: "+str(options.calls))
 ui.update_check.check()
 await t.frames()
 t.check(options.calls.size()==1,"UPDATE check_in_flight_ignores_second_call: a second check() while busy issues no request: "+str(options.calls))
 t.check(emitted.is_empty(),"UPDATE check_in_flight_ignores_second_call: a second check() while busy emits no checked: "+str(emitted.size()))
 ui.update_check.transport=answers
 ui.update_check.deliver(HTTPRequest.RESULT_SUCCESS,200,PackedStringArray(),served.manifest)
 await t.frames()
 t.check(options.calls.size()==2,"UPDATE check_in_flight_ignores_second_call: the in-flight check still reads the signature after the ignored call: "+str(options.calls))
 t.check(emitted.size()==1,"UPDATE check_in_flight_ignores_second_call: the finished check emits checked exactly once: "+str(emitted.size()))
 t.check(not ui.update_check.busy and String(ui.update_check.offer.get("version",""))==newer_version(),"UPDATE check_in_flight_ignores_second_call: exactly one offer comes out of the completed check: "+str(ui.update_check.offer))
 t.check(ui.find_child("HomeUpdateNotice",true,false)!=null,"UPDATE check_in_flight_ignores_second_call: the completed check still updates the home notice")

# An empty [update] manifest_url is not a usable target. The startup gate refuses it and
# the manual "check now" entry answers url without a request, so a missing configuration
# never turns into a network attempt and never shows a notice.
static func empty_manifest_url_sends_no_request(t) -> void:
 var previous=ProjectSettings.get_setting("update/manifest_url","")
 ProjectSettings.set_setting("update/manifest_url","")
 var options=harness({})
 var ui=await boot(t,options)
 t.check(String(Check._secure_url()).is_empty(),"UPDATE empty_manifest_url_sends_no_request: an empty manifest_url is not a usable https target")
 t.check(not ui.update_check.auto_allowed(),"UPDATE empty_manifest_url_sends_no_request: the automatic start refuses an empty manifest_url")
 t.check(options.calls.is_empty(),"UPDATE empty_manifest_url_sends_no_request: booting with an empty manifest_url sends no request: "+str(options.calls))
 await open_options(t,ui)
 await Click.press(t,"UpdateCheckNow")
 await t.frames()
 t.check(options.calls.is_empty(),"UPDATE empty_manifest_url_sends_no_request: the manual check sends no request for an empty manifest_url: "+str(options.calls))
 t.check(not ui.update_check.busy and String(ui.update_check.offer.get("reason",""))=="url","UPDATE empty_manifest_url_sends_no_request: the manual check answers url without leaving a pending request: "+str(ui.update_check.offer))
 t.check(ui.find_child("HomeUpdateNotice",true,false)==null,"UPDATE empty_manifest_url_sends_no_request: an empty manifest_url shows no home notice")
 t.check(ui.find_child("UpdateCheckStatus",true,false)==null,"UPDATE empty_manifest_url_sends_no_request: an empty manifest_url shows no settings status text")
 ProjectSettings.set_setting("update/manifest_url",previous)

# docs/spec/update-check.md: the check node is created before the scene enters the tree, so a
# host freed without ever entering it must release the node itself (ui/main.gd::_notification,
# NOTIFICATION_PREDELETE); otherwise it leaks and only shows as an engine exit error.
# The nearest counter-example is a booted host: its check is parented, so the scene tree owns it
# and the PREDELETE branch must not free it a second time.
static func host_free_releases_unparented_check(t) -> void:
 var host=load("res://ui/main.gd").new()
 var check_ref=weakref(host.update_check)
 t.check(check_ref.get_ref()!=null and host.update_check.get_parent()==null,"UPDATE host_free_releases_unparented_check: a host that never entered the tree owns an unparented update check")
 host.free()
 t.check(check_ref.get_ref()==null,"UPDATE host_free_releases_unparented_check: freeing a host before the tree must release its unparented update check")
 var booted=await boot(t,harness({}))
 t.check(booted.update_check.get_parent()!=null,"UPDATE host_free_releases_unparented_check: a booted host's update check is parented, so the scene tree releases it")

# ---- 引导挂载后的版本身份（docs/spec/update-check.md「引导挂载与版本身份」）------------------------
# The window title and the feedback report both read the effective version through the store; a
# scripted harness cannot run boot.gd, so the cases record the mount the way boot.gd does
# (Store.record_mounted) and assert what the production main.tscn shows. Stores are injected under
# res://build/, never the real user://updates.

static func mounted_version_reaches_title_and_report(t) -> void:
 var Store=Cases.boot_load(t,"mounted_version_reaches_title_and_report",Cases.BOOT_STORE_PATH)
 if Store==null: return
 Store.record_mounted(Cases.PATCH_A)
 var ui=await boot(t,harness({}))
 var title=ui.get_window().title
 t.check(title.ends_with(" v"+Cases.PATCH_A),"UPDATE mounted_version_reaches_title_and_report: the window title ends with the mounted version: "+title)
 t.check(title.begins_with(str(ProjectSettings.get_setting("application/config/name",""))),"UPDATE mounted_version_reaches_title_and_report: the title keeps the project name in front: "+title)
 ui.feedback_report.draft.context={}
 ui.feedback_report._capture_context()
 t.check(String(ui.feedback_report.draft.context.get("version",""))==Cases.PATCH_A and String(ui.feedback_report.payload().context.version)==Cases.PATCH_A,"UPDATE mounted_version_reaches_title_and_report: the feedback report describes the mounted code: "+str(ui.feedback_report.draft.context))
 Store.record_mounted("")

# Nearest negative: a patch that was recorded but not mounted never reaches the title or the report.
static func unmounted_patch_reports_baseline(t) -> void:
 var Store=Cases.boot_load(t,"unmounted_patch_reports_baseline",Cases.BOOT_STORE_PATH)
 if Store==null: return
 var baseline=Store.baseline_version()
 var store=Store.new(Cases.boot_root("ui-unmounted"))
 store.write_state(Cases.boot_state(baseline,Cases.boot_entry(store,Cases.PATCH_A)))
 var ui=await boot(t,harness({}))
 var title=ui.get_window().title
 t.check(title.ends_with(" v"+baseline) and not title.contains(Cases.PATCH_A),"UPDATE unmounted_patch_reports_baseline: the title reports the baseline when nothing was mounted: "+title)
 ui.feedback_report.draft.context={}
 ui.feedback_report._capture_context()
 t.check(String(ui.feedback_report.draft.context.get("version",""))==baseline,"UPDATE unmounted_patch_reports_baseline: the feedback report reports the baseline: "+str(ui.feedback_report.draft.context))

# The host proves the session after startup restore: only a pending patch that was actually
# mounted this process is promoted; a pending patch nobody mounted stays pending.
static func start_marks_boot_succeeded(t) -> void:
 var Store=Cases.boot_load(t,"start_marks_boot_succeeded",Cases.BOOT_STORE_PATH)
 if Store==null: return
 var baseline=Store.baseline_version()
 var mounted_store=Store.new(Cases.boot_root("ui-proved"))
 mounted_store.write_state(Cases.boot_state(baseline,{},Cases.boot_entry(mounted_store,Cases.PATCH_A),Cases.PATCH_A))
 Store.record_mounted(Cases.PATCH_A)
 var options=harness({})
 options["store"]=mounted_store
 await boot(t,options)
 var state=mounted_store.load_state()
 t.check(String(state.mounting).is_empty() and String(state.active.get("to",""))==Cases.PATCH_A and state.pending.is_empty(),"UPDATE start_marks_boot_succeeded: startup clears the marker and promotes the mounted pending patch: "+str(state))
 Store.record_mounted("")
 var idle_store=Store.new(Cases.boot_root("ui-idle"))
 idle_store.write_state(Cases.boot_state(baseline,{},Cases.boot_entry(idle_store,Cases.PATCH_B)))
 var idle_options=harness({})
 idle_options["store"]=idle_store
 await boot(t,idle_options)
 var idle_state=idle_store.load_state()
 t.check(String(idle_state.get("pending",{}).get("to",""))==Cases.PATCH_B and idle_state.active.is_empty(),"UPDATE start_marks_boot_succeeded: a pending patch that was not mounted this process is not promoted: "+str(idle_state))

# ---- 主页补丁提示（docs/spec/update-check.md「主页补丁提示」）------------------------------
# The check node gets an injected store under res://build/ (its identity matches the patch entry),
# the manifest carries one patch for that baseline, and every download request goes to the
# download stand-in installed by boot: it records (url, file, limit), plays one scripted step
# ({write, result, status, hold}) and by default holds the request in flight. No byte leaves the
# machine. Assertions read the phase meta, node names and failure IDs, never localized text.

static func patch_options(label: String, overrides: Dictionary={}) -> Dictionary:
 var store=RunningStore.new(Cases.boot_root("ui-dl-"+label))
 var to=newer_version()
 var content=Cases.boot_content(to,Cases.DL_SIZE)
 var patch={"from":RunningStore.baseline_version(),"to":to,"url":Cases.DL_URL,"mirror":Cases.DL_MIRROR,"bytes":content.size(),"sha256":Cases.sha_hex(content)}
 var settings=overrides.duplicate()
 if not settings.has("patches"): settings["patches"]=[patch]
 var options=harness(signed(to,false,settings),String(overrides.get("prefs","")))
 options["patch_store"]=store
 options["patch"]=patch
 options["content"]=content
 return options

static func patch_phase(ui) -> String:
 var notice=ui.find_child("HomeUpdateNotice",true,false)
 return String(notice.get_meta("update_phase","")) if notice!=null else ""

static func download_urls(options: Dictionary) -> Array:
 return options.downloads.map(func(row: Dictionary) -> String: return String(row.url))

static func has_nodes(ui, names: Array) -> bool:
 for name in names:
  var node=ui.find_child(name,true,false)
  if node==null or not node.is_visible_in_tree(): return false
 return true

static func good_step(options: Dictionary) -> Dictionary:
 return {"write":options.content}

static func bad_hash_step(options: Dictionary) -> Dictionary:
 var bytes=PackedByteArray(options.content)
 bytes[bytes.size()-1]=bytes[bytes.size()-1]^0xff
 return {"write":bytes}

# A settings file that only turns the automatic download off; boot loads it through the production
# initialize, exactly as a later launch would.
static func auto_off_prefs() -> String:
 var prefs=Cases.prefs_path()
 var config=ConfigFile.new()
 config.set_value("update","auto_download",false)
 config.save(prefs)
 return prefs

static func boot_patch(t, options: Dictionary) -> Control:
 var ui=await boot(t,options)
 if options.has("prefs"): ui.display_settings.initialize(ui.get_window(),true)
 ui.update_check.check()
 await t.frames()
 return ui

# Wiring proof: the production main.tscn with its own display settings left at the factory default
# (update_auto_download is never injected), a startup check that answers a patch offer, and the
# download that follows comes from update_check.gd::_finish reading the real host's settings.
static func patch_offer_auto_downloads_on_start(t) -> void:
 var options=patch_options("auto")
 var ui=await boot(t,options)
 t.check(ui.display_settings.update_auto_download,"UPDATE patch_offer_auto_downloads_on_start: a fresh settings object downloads automatically")
 ui.update_check.check()
 await t.frames()
 t.check(options.downloads.size()==1 and String(options.downloads[0].url)==Cases.DL_URL and int(options.downloads[0].limit)==int(options.patch.bytes),"UPDATE patch_offer_auto_downloads_on_start: exactly one download request, to the patch link, limited to the patch size: "+str(options.downloads))
 t.check(patch_phase(ui)=="downloading" and has_nodes(ui,["HomeUpdateProgress","HomeUpdateCancel"]),"UPDATE patch_offer_auto_downloads_on_start: the notice shows the downloading phase with progress and cancel: "+patch_phase(ui))
 await Click.press(t,"HomeOptions")
 await t.frames()
 t.check(ui.show_options,"UPDATE patch_offer_auto_downloads_on_start: the settings page opens while the download runs")
 await Click.press(t,"CloseDrawer")
 await t.frames()
 var new_game=ui.find_child("HomeNewGame",true,false)
 t.check(not ui.show_options and new_game!=null and new_game.is_visible_in_tree() and not new_game.disabled,"UPDATE patch_offer_auto_downloads_on_start: back on the home page the start button stays usable")
 t.check(JSON.stringify(ui.game.state)==String(options.state),"UPDATE patch_offer_auto_downloads_on_start: the download never touches the run state")
 var full=harness(signed(newer_version()))
 full["patch_store"]=options.patch_store
 var plain=await boot_patch(t,full)
 t.check(full.downloads.is_empty() and patch_phase(plain)=="full","UPDATE patch_offer_auto_downloads_on_start: an offer without a patch downloads nothing and shows the full notice: "+str(full.downloads)+" "+patch_phase(plain))

static func download_progress_updates_in_place(t) -> void:
 var options=patch_options("progress")
 var ui=await boot_patch(t,options)
 var notice=ui.find_child("HomeUpdateNotice",true,false)
 var bar=ui.find_child("HomeUpdateProgress",true,false)
 t.check(notice!=null and bar!=null,"UPDATE download_progress_updates_in_place: the downloading notice has a progress bar")
 if notice==null or bar==null: return
 var id=notice.get_instance_id()
 var seen=[]
 for received in [64,192]:
  options.meter=received
  ui.update_check._poll_progress()
  await t.frames()
  var current=ui.find_child("HomeUpdateProgress",true,false)
  seen.append([int(current.value) if current!=null else -1,int(current.max_value) if current!=null else -1])
 var after=ui.find_child("HomeUpdateNotice",true,false)
 t.check(seen==[[64,int(options.patch.bytes)],[192,int(options.patch.bytes)]],"UPDATE download_progress_updates_in_place: the bar follows the reported bytes against the patch size: "+str(seen))
 t.check(after!=null and after.get_instance_id()==id,"UPDATE download_progress_updates_in_place: progress ticks never rebuild the home notice")

static func patch_offer_waits_when_auto_off(t) -> void:
 var options=patch_options("waits",{"prefs":auto_off_prefs()})
 var ui=await boot_patch(t,options)
 t.check(not ui.display_settings.update_auto_download,"UPDATE patch_offer_waits_when_auto_off: the saved switch is loaded off")
 t.check(options.downloads.is_empty(),"UPDATE patch_offer_waits_when_auto_off: no download request while the switch is off: "+str(options.downloads))
 t.check(patch_phase(ui)=="available" and has_nodes(ui,["HomeUpdateInstall","HomeUpdateWeb"]),"UPDATE patch_offer_waits_when_auto_off: the notice offers install and web download: "+patch_phase(ui))
 var notice=ui.find_child("HomeUpdateNotice",true,false)
 var text=t.visible_text(notice) if notice!=null else ""
 var patch_size="%.1f" % (float(options.patch.bytes)/1048576.0)
 t.check(patch_size!=size_text() and text.contains(patch_size) and not text.contains(size_text()) and text.contains(String(options.patch.to)),"UPDATE patch_offer_waits_when_auto_off: the notice names the patch target and the patch size, not the full package: "+text)
 var on=patch_options("waits-on")
 await boot_patch(t,on)
 t.check(on.downloads.size()==1,"UPDATE patch_offer_waits_when_auto_off: with the switch on the same offer downloads once: "+str(on.downloads))

static func install_now_starts_download(t) -> void:
 var options=patch_options("install",{"prefs":auto_off_prefs()})
 var ui=await boot_patch(t,options)
 await Click.press(t,"HomeUpdateInstall")
 await t.frames()
 t.check(download_urls(options)==[Cases.DL_URL],"UPDATE install_now_starts_download: pressing install sends one request to the patch link: "+str(download_urls(options)))
 t.check(patch_phase(ui)=="downloading","UPDATE install_now_starts_download: the notice turns to downloading: "+patch_phase(ui))

static func cancel_offers_retry_and_web(t) -> void:
 var options=patch_options("cancel")
 var ui=await boot_patch(t,options)
 await Click.press(t,"HomeUpdateCancel")
 await t.frames()
 var reason=ui.find_child("HomeUpdateReason",true,false)
 t.check(patch_phase(ui)=="failed" and reason!=null and String(reason.get_meta("update_reason",""))=="cancelled","UPDATE cancel_offers_retry_and_web: cancelling shows the failed phase with reason cancelled: "+patch_phase(ui))
 t.check(has_nodes(ui,["HomeUpdateRetry","HomeUpdateWeb"]) and ui.find_child("HomeUpdateCancel",true,false)==null,"UPDATE cancel_offers_retry_and_web: the cancelled notice offers retry and web download")
 t.check(options.downloads.size()==1,"UPDATE cancel_offers_retry_and_web: cancelling does not fall back to the mirror: "+str(download_urls(options)))

static func ready_offers_restart_and_later(t) -> void:
 var options=patch_options("ready")
 options.dl_steps=[good_step(options)]
 var ui=await boot_patch(t,options)
 t.check(String(ui.update_check.download.state)=="ready","UPDATE ready_offers_restart_and_later: a verified download is ready: "+str(ui.update_check.download))
 t.check(patch_phase(ui)=="ready" and has_nodes(ui,["HomeUpdateRestart","HomeUpdateLater"]) and ui.find_child("HomeUpdateCancel",true,false)==null,"UPDATE ready_offers_restart_and_later: the ready notice offers restart and later, no cancel: "+patch_phase(ui))

static func ready_ui(t, label: String) -> Dictionary:
 var options=patch_options(label)
 options.dl_steps=[good_step(options)]
 options["launched"]=[]
 options["quits"]=[]
 var ui=await boot(t,options)
 ui.process_launcher=func(path: String, args: PackedStringArray) -> int:
  options.launched.append([path,args])
  return int(options.get("pid",4242))
 ui.quit_request=func() -> void: options.quits.append(options.launched.size())
 ui.update_check.check()
 await t.frames()
 return {"ui":ui,"options":options}

static func restart_launches_then_quits(t) -> void:
 var made=await ready_ui(t,"restart")
 var ui=made.ui
 var options=made.options
 await Click.press(t,"HomeUpdateRestart")
 await t.frames()
 t.check(options.launched.size()==1 and String(options.launched[0][0])==OS.get_executable_path() and options.launched[0][1]==OS.get_cmdline_args(),"UPDATE restart_launches_then_quits: one new process with this executable and its arguments: "+str(options.launched))
 t.check(options.quits==[1],"UPDATE restart_launches_then_quits: the current process quits once, after the launch: "+str(options.quits))
 var refused=await ready_ui(t,"restart-refused")
 refused.options["pid"]=-1
 await Click.press(t,"HomeUpdateRestart")
 await t.frames()
 t.check(refused.options.launched.size()==1 and refused.options.quits.is_empty(),"UPDATE restart_launches_then_quits: a launcher without a process never quits: "+str(refused.options.quits))
 t.check(patch_phase(refused.ui)=="ready" and has_nodes(refused.ui,["HomeUpdateRestartFailed","HomeUpdateRestart"]),"UPDATE restart_launches_then_quits: the failed restart keeps the ready notice and says so: "+patch_phase(refused.ui))
 var early=patch_options("restart-early")
 early["launched"]=[]
 var idle=await boot_patch(t,early)
 idle.process_launcher=func(path: String, args: PackedStringArray) -> int:
  early.launched.append([path,args])
  return 4242
 idle.quit_request=func() -> void: pass
 idle._restart_for_update()
 t.check(early.launched.is_empty(),"UPDATE restart_launches_then_quits: outside the ready phase the restart entry starts nothing: "+str(early.launched))

static func later_hides_notice_for_session(t) -> void:
 var made=await ready_ui(t,"later")
 var ui=made.ui
 var options=made.options
 var pending=options.patch_store.load_state().pending
 ui.render(ui.view)
 await t.frames()
 t.check(patch_phase(ui)=="ready","UPDATE later_hides_notice_for_session: before later the home page keeps showing ready: "+patch_phase(ui))
 await Click.press(t,"HomeUpdateLater")
 await t.frames()
 t.check(ui.find_child("HomeUpdateNotice",true,false)==null,"UPDATE later_hides_notice_for_session: later hides the notice")
 await open_options(t,ui)
 await Click.press(t,"CloseDrawer")
 await t.frames()
 ui.render(ui.view)
 await t.frames()
 t.check(ui.find_child("HomeUpdateNotice",true,false)==null,"UPDATE later_hides_notice_for_session: the notice stays hidden after visiting the settings page")
 t.check(options.launched.is_empty() and options.patch_store.load_state().pending==pending and not pending.is_empty(),"UPDATE later_hides_notice_for_session: later neither restarts nor changes the pending patch: "+str(pending))

static func both_sources_failed_shows_reason(t) -> void:
 var options=patch_options("failed")
 options.dl_steps=[bad_hash_step(options),bad_hash_step(options)]
 var ui=await boot_patch(t,options)
 var reason=ui.find_child("HomeUpdateReason",true,false)
 t.check(download_urls(options)==[Cases.DL_URL,Cases.DL_MIRROR],"UPDATE both_sources_failed_shows_reason: the main link then the mirror were tried: "+str(download_urls(options)))
 t.check(patch_phase(ui)=="failed" and reason!=null and String(reason.get_meta("update_reason",""))==String(ui.update_check.download.reason) and String(ui.update_check.download.reason)=="hash","UPDATE both_sources_failed_shows_reason: the failed notice carries the download's own reason: "+str(ui.update_check.download.reason))
 t.check(has_nodes(ui,["HomeUpdateRetry","HomeUpdateWeb"]),"UPDATE both_sources_failed_shows_reason: the failed notice offers retry and web download")

static func retry_restarts_from_main(t) -> void:
 var options=patch_options("retry")
 options.dl_steps=[bad_hash_step(options),bad_hash_step(options)]
 var ui=await boot_patch(t,options)
 await Click.press(t,"HomeUpdateRetry")
 await t.frames()
 t.check(download_urls(options).size()==3 and String(download_urls(options)[2])==Cases.DL_URL,"UPDATE retry_restarts_from_main: retry starts again from the main link: "+str(download_urls(options)))
 t.check(patch_phase(ui)=="downloading","UPDATE retry_restarts_from_main: the notice turns to downloading: "+patch_phase(ui))
 ui.update_check.deliver_download(HTTPRequest.RESULT_CANT_CONNECT,0,PackedStringArray())
 await t.frames()
 var urls=download_urls(options)
 var attempts=ui.update_check.download.attempts
 t.check(urls.size()==4 and String(urls[3])==Cases.DL_MIRROR and attempts.size()==1 and String(attempts[0].source)=="url","UPDATE retry_restarts_from_main: a failed retry still falls back to the mirror once, counting from the main link: "+str(urls)+" "+str(attempts))

static func web_download_opens_full_page(t) -> void:
 var options=patch_options("web",{"prefs":auto_off_prefs()})
 var ui=await boot_patch(t,options)
 await Click.press(t,"HomeUpdateWeb")
 t.check(options.opened==[Cases.URL] and options.downloads.is_empty(),"UPDATE web_download_opens_full_page: web download in the available phase opens the full package page only: "+str(options.opened))
 await Click.press(t,"HomeUpdateInstall")
 await t.frames()
 await Click.press(t,"HomeUpdateCancel")
 await t.frames()
 var requests=options.downloads.size()
 await Click.press(t,"HomeUpdateWeb")
 t.check(patch_phase(ui)=="failed" and options.opened==[Cases.URL,Cases.URL] and options.downloads.size()==requests,"UPDATE web_download_opens_full_page: web download in the failed phase opens the same page and starts no download: "+str(options.opened))
 ui._open_update_url("http://update.magicspire.xyz/plain")
 t.check(options.opened.size()==2,"UPDATE web_download_opens_full_page: a non-https address never launches: "+str(options.opened))

static func full_notice_single_button_when_same_link(t) -> void:
 var options=harness(signed(newer_version(),false,{"full":{"mirror":Cases.URL}}))
 var ui=await boot_patch(t,options)
 t.check(patch_phase(ui)=="full" and has_nodes(ui,["HomeUpdateDownload"]) and ui.find_child("HomeUpdateMirror",true,false)==null,"UPDATE full_notice_single_button_when_same_link: one download button when both links are the same: "+patch_phase(ui))
 await Click.press(t,"HomeUpdateDownload")
 t.check(options.opened==[Cases.URL],"UPDATE full_notice_single_button_when_same_link: the single button opens the full package link: "+str(options.opened))

static func auto_download_toggle_persists(t) -> void:
 var prefs=Cases.prefs_path()
 var options=patch_options("toggle",{"prefs":prefs})
 var ui=await boot(t,options)
 ui.display_settings.persistence_enabled=true
 t.check(ui.display_settings.update_auto_download and ui.display_settings.update_check_enabled,"UPDATE auto_download_toggle_persists: both switches are on by default")
 await open_options(t,ui)
 var toggle=ui.find_child("UpdateAutoDownload",true,false)
 t.check(toggle!=null and toggle.is_visible_in_tree() and toggle.button_pressed,"UPDATE auto_download_toggle_persists: the display tab shows the automatic download switch on")
 await Click.press(t,"UpdateAutoDownload")
 await t.frames()
 t.check(not ui.display_settings.update_auto_download and ui.display_settings.update_check_enabled,"UPDATE auto_download_toggle_persists: the switch turns only the automatic download off")
 var config=ConfigFile.new()
 t.check(config.load(prefs)==OK and config.get_value("update","auto_download",true)==false and config.get_value("update","check_on_start",false)==true and config.has_section("display"),"UPDATE auto_download_toggle_persists: the choice is saved next to the startup switch in the existing settings file")
 await Click.press(t,"UpdateCheckEnabled")
 await t.frames()
 t.check(not ui.display_settings.update_check_enabled and not ui.display_settings.update_auto_download,"UPDATE auto_download_toggle_persists: the startup switch leaves the automatic download setting alone")
 await Click.press(t,"UpdateCheckEnabled")
 await t.frames()
 var again=await boot(t,options)
 again.display_settings.initialize(again.get_window(),true)
 t.check(not again.display_settings.update_auto_download and again.display_settings.update_check_enabled,"UPDATE auto_download_toggle_persists: the saved choice is loaded on the next launch")
 again.update_check.check()
 await t.frames()
 t.check(options.downloads.is_empty() and patch_phase(again)=="available","UPDATE auto_download_toggle_persists: with the switch off a patch offer waits: "+str(options.downloads))
 await Click.press(t,"HomeUpdateInstall")
 await t.frames()
 t.check(download_urls(options)==[Cases.DL_URL],"UPDATE auto_download_toggle_persists: the manual install still downloads with the switch off: "+str(download_urls(options)))

# docs/spec/update-check.md「输入域」自动检查门槛: the suite itself is a scripted run, which the gate
# always refuses, so the case stands the session up as a player session through
# update_check.gd::scripted_override and judges the player switch on its own. A host without the
# switch off passes; the switch off refuses and _start_update_check sends nothing and downloads nothing.
# A missing host (no switch to read) is not pinned here.
static func startup_gate_follows_player_switch(t) -> void:
 var options=patch_options("gate")
 var ui=await boot(t,options)
 var check=ui.update_check
 t.check(not check.auto_allowed(),"UPDATE startup_gate_follows_player_switch: a scripted run never auto-checks, whatever the switch says")
 check.scripted_override=false
 t.check(is_instance_valid(check.host) and ui.display_settings.update_check_enabled and check.auto_allowed(),"UPDATE startup_gate_follows_player_switch: a player session with the switch on and a host auto-checks")
 ui.display_settings.update_check_enabled=false
 t.check(not check.auto_allowed(),"UPDATE startup_gate_follows_player_switch: the switch off refuses the automatic check")
 ui._start_update_check()
 await t.frames(3)
 t.check(options.calls.is_empty() and options.downloads.is_empty(),"UPDATE startup_gate_follows_player_switch: the switch off sends no check request and no download request: "+str(options.calls)+" "+str(options.downloads))
 ui.display_settings.update_check_enabled=true
 ui._start_update_check()
 await t.frames(3)
 t.check(options.calls.size()==2 and options.downloads.size()==1,"UPDATE startup_gate_follows_player_switch: the switch on lets the startup entry check and download: "+str(options.calls)+" "+str(options.downloads))

# docs/spec/update-check.md「补丁下载」卡住检测: the stalled-source rule runs on the node's own timer,
# so the case reads the real wiring (not a hand-called _poll_progress): the timer runs at the tick
# length while downloading, is connected to _poll_progress, and is stopped after a cancel, a failure
# and a completed download.
static func stall_ticker_runs_only_while_downloading(t) -> void:
 var options=patch_options("ticker")
 var ui=await boot_patch(t,options)
 var check=ui.update_check
 var ticker=check._ticker
 t.check(String(check.download.state)=="downloading" and ticker!=null and ticker.is_inside_tree() and not ticker.is_stopped(),"UPDATE stall_ticker_runs_only_while_downloading: the ticker runs while a download does: "+str(check.download.state))
 t.check(ticker!=null and is_equal_approx(ticker.wait_time,Check.DOWNLOAD_TICK_SECONDS) and ticker.timeout.is_connected(check._poll_progress),"UPDATE stall_ticker_runs_only_while_downloading: the ticker ticks at DOWNLOAD_TICK_SECONDS and feeds _poll_progress")
 if ticker==null: return
 check.cancel_download()
 t.check(String(check.download.reason)=="cancelled" and ticker.is_stopped(),"UPDATE stall_ticker_runs_only_while_downloading: a cancel stops the ticker")
 options.dl_steps=[{"result":HTTPRequest.RESULT_CANT_CONNECT,"status":0},{"result":HTTPRequest.RESULT_CANT_CONNECT,"status":0}]
 check.download_patch(options.patch)
 t.check(String(check.download.state)=="failed" and ticker.is_stopped(),"UPDATE stall_ticker_runs_only_while_downloading: a failed download stops the ticker: "+str(check.download.state))
 options.dl_steps=[good_step(options)]
 check.download_patch(options.patch)
 t.check(String(check.download.state)=="ready" and ticker.is_stopped(),"UPDATE stall_ticker_runs_only_while_downloading: a completed download stops the ticker: "+str(check.download.state))

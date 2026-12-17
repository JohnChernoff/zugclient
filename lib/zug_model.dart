library zugclient;

import 'dart:async';
import 'dart:collection';
import 'dart:math';
import 'package:audioplayers/audioplayers.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:font_awesome_flutter/font_awesome_flutter.dart';
import 'package:logging/logging.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zug_net/oauth_client.dart';
import 'package:zug_net/zug_sock.dart';
import 'package:zug_utils/zug_dialogs.dart';
import 'package:zugclient/zug_app.dart';
import 'package:zugclient/zug_area.dart';
import 'package:zugclient/zug_mess.dart';
import 'package:zugclient/zug_option.dart';
import 'package:zugclient/zug_user.dart';
import 'zug_fields.dart';
import 'package:universal_html/html.dart' as html;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:oauth2/oauth2.dart' as oauth2;
import 'dart:io' show Platform;
import 'dart:convert';
import 'package:package_info_plus/package_info_plus.dart';

typedef MsgData = Map<String,dynamic>;

enum AudioOpt {sound,soundVol,music,musicVol}
enum ZugClientOpt {debug}
enum LoginType {
  none(null, Icon(Icons.person_outline)),
  bot(null, Icon(Icons.smart_toy_outlined)),
  lichess("lichess.org", FaIcon(FontAwesomeIcons.chessKnight)),
  google("google.com", FaIcon(FontAwesomeIcons.google));

  final String? url;
  final Widget icon;
  const LoginType(this.url, this.icon);

  static LoginType? fromString(String str) {
    for (LoginType t in values) {
      if (str.toLowerCase() == t.name) return t;
    }
    return null;
  }
}

/// A link-only seek: it never appears in the area list and can only be
/// matched by someone who knows [id] (see ZugModel.challengeLink).
class Challenge {
  final String id;
  final UniqueName? creator;
  final DateTime? expires;
  final MsgData data; // opaque, game-specific settings
  const Challenge(this.id, this.creator, this.expires, this.data);
  factory Challenge.fromData(dynamic d) {
    final c = d[fieldChallenge] ?? d;
    return Challenge(
      c[fieldChallengeID],
      c[fieldCreator] != null ? UniqueName.fromData(c[fieldCreator]) : null,
      c[fieldExpires] != null ? DateTime.fromMillisecondsSinceEpoch(c[fieldExpires]) : null,
      c[fieldData],
    );
  }
}

abstract class ZugModel extends ChangeNotifier {
  final ValueNotifier<Enum> _pageNotifier;
  static const optPrefix = "ZugClientOption";
  static final log = Logger('ClientLogger');
  static const noAreaID = "-";
  static const noAreaTitle = "-";
  static const servString = "serv";
  final LoginType defLogType;

  bool showServMess;
  bool localServer;
  bool noServer = false;
  String modelName = "ZugClient";
  PackageInfo? packageInfo;
  String domain;
  int port;
  String remoteEndpoint;
  UniqueName? userName;
  String areaName = "Area";
  bool isConnected = false;
  bool isLoggedIn = false;
  bool authenticating = false;
  ZugSock? sock;
  oauth2.Client? authClient; // = oauth2.Client(oauth2.Credentials(""));
  Map<String,Area> areas = {};
  MessageList messages = MessageList();
  late final Area noArea;
  late Area currentArea;
  final Map<Enum,Function(MsgData)> _functionMap = {};
  final Map<Enum,Completer<dynamic>> _waitMap = {};
  SharedPreferences? prefs;
  final Map<String,ZugOption> _options = {};
  LoginType? loginType;
  String? serverVersion;
  final clipPlayer = AudioPlayer();
  final trackPlayer = AudioPlayer();
  ShuffleInfo _currentShuffle = ShuffleInfo();
  Random rng = Random();
  double volume = .5;
  static bool defaultSound = false;
  int? id;
  bool autoLog = false;
  bool localDebug = true;
  bool errPopup = false;
  bool javalinServer;
  bool helpMode = false;
  bool seeking = false;
  Queue<String> msgQueue = Queue<String>();
  bool _draining = false;
  bool switchback = true;

  final Map<String,Future<void> Function(String)> linkHandlers = {};
  MapEntry<String,String>? pendingLink; //a launch link waiting for login to complete

  //String? autoJoinTitle;
  String? webBaseUrl; //e.g. "https://bingochess.com/" - only needed to build links on non-web clients

  final Map<String,Challenge> challenges = {}; //this user's open challenges
  final ValueNotifier<MessageScope> chatScope = ValueNotifier(MessageScope.server);
  Map<String,ValueNotifier<bool?>> dialogTracker = {};
  ValueNotifier<Enum> get pageNotifier => _pageNotifier;
  Enum get currentPage => _pageNotifier.value; //set currentPage(PageType p) => _pageNotifier.value = p;
  final ValueNotifier<bool> blackout = ValueNotifier(false);

  void gotoPage(Enum p) {
    log.fine("-> ${p.name}");
    _pageNotifier.value = p;
  }

  Future<void> gotoPageThroughBlack(Enum p, {Duration fade = const Duration(milliseconds: 300)}) async {
    blackout.value = true;            // ValueNotifier<bool> the overlay listens to
    await Future.delayed(fade);
    gotoPage(p);
    blackout.value = false;
  }

  Area createArea(MsgData? data);

  ZugModel(this.domain,this.port,this.remoteEndpoint, this.prefs, { this.defLogType = LoginType.none,
    FirebaseOptions? firebaseOptions, this.showServMess = false, this.localServer = false, this.javalinServer = false}) : _pageNotifier = ValueNotifier<Enum>(PageType.splash) {
    //_endClipListener = clipPlayer.onPlayerComplete.listen((v) => log.info("done"));
    trackPlayer.stop();
    log.info("Prefs: ${prefs.toString()}");
    loadOptions([
      (AudioOpt.sound,ZugOption(true,label: "Sound")),
      (AudioOpt.soundVol,ZugOption(50,min: 0, max: 100, inc: 1,label: "Sound Volume")),
      (AudioOpt.music,ZugOption(false,label: "Music")),
      (AudioOpt.musicVol,ZugOption(50,min: 0, max: 100, inc: 1,label: "Music Volume")),
    ]);
    //if (localServer) loadOptions([(ZugClientOpt.debug,ZugOption(localDebug,label: "Debug"))]);
    noArea = getOrCreateArea(null);
    currentArea = noArea;
    PackageInfo.fromPlatform().then((PackageInfo info) {
      packageInfo = info;
      log.info(info.toString());
      notifyListeners(); //why?
    });
    addFunctions({
      ServMsg.none: handleNoFun,
      ServMsg.ping: handlePing,
      ServMsg.obs: handleObs,
      ServMsg.unObs: handleUnObs,
      ServMsg.reqLogin: handleLogin,
      ServMsg.noLog: loggedOut,
      ServMsg.logOK: loggedIn,
      ServMsg.errMsg: handleErrorMsg,
      ServMsg.alertMsg: handleAlertMsg,
      ServMsg.privMsg: handlePrivMsg,
      ServMsg.servMsg: handleServMsg,
      ServMsg.servUserMsg: handleServMsg,
      ServMsg.areaMsg: handleAreaMsg,
      ServMsg.areaUserMsg: handleAreaMsg,
      ServMsg.areaList: handleAreaList,
      ServMsg.joinArea : handleJoin,
      ServMsg.partArea : handlePart,
      ServMsg.startArea : handleStart,
      ServMsg.updateArea: handleUpdateArea,
      ServMsg.createArea : handleCreateArea,
      ServMsg.updateOccupant: handleUpdateOccupant,
      ServMsg.updateOccupants: handleUpdateOccupants,
      ServMsg.updateOptions: handleUpdateOptions,
      ServMsg.updateAreaList: handleUpdateAreaList,
      ServMsg.phase : handleNewPhase,
      ServMsg.reqResponse : handleResponseRequest,
      ServMsg.cancelledResponse : handleCancelledRequest,
      ServMsg.completedResponse : handleCompletedRequest,
      ServMsg.version: handleVersion,
      ServMsg.updateServ : handleUpdateServ,
      ServMsg.seekCreated : handleSeekCreation,
      ServMsg.seekMatched : handleSeekMatch,
      ServMsg.seekCancelled : handleSeekCancelled,
      ServMsg.challengeCreated : handleChallengeCreated,
      ServMsg.challengeInfo : handleChallengeInfo,
      ServMsg.challengeClosed : handleChallengeClosed,
    });
    if (firebaseOptions != null) initFirebase(firebaseOptions);

    linkHandlers["goto"] = (title) async { if (await confirmGoto(title)) joinArea(title); };
    linkHandlers["challenge"] = offerChallenge;

    connect();

  }

  void addFunctions(Map<Enum, Function(MsgData data)> functions) {
    _functionMap.addAll(functions);
  }

  Map<Enum,Function> getFunctions() { return _functionMap; }

  bool awaiting(Enum e) => _waitMap.containsKey(e)
      ? !_waitMap[e]!.isCompleted : false;

  Future<void> initFirebase(FirebaseOptions fireOpts) async {
    //await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform,);
    await Firebase.initializeApp(options: fireOpts);
    FirebaseAuth.instance
        .authStateChanges()
        .listen((User? user) {
      if (user == null) {
        log.info('User is currently signed out!');
      } else {
        log.info('${user.displayName} is signed in!');
      }
    });
  }

  void newArea({String? title, autoJoin = true}) {
    if (title != null) {
      send(ClientMsg.newArea, data: {fieldAreaID: title});
    }
    else {
      ZugDialogs.getString('Choose Title',userName?.name ?? "?")
          .then((t) => send(ClientMsg.newArea, data: {fieldAreaID: t, fieldAutoJoin: autoJoin}));
    }
  }

  Future<dynamic> seekArea({bool pool = true, dynamic data = ""}) {
    if (pool) {
      return send(ClientMsg.seek, data: data);
    } else {
      return send(ClientMsg.joinArea);
    }
  }

  void handleSeekCreation(MsgData data) {
    log.info("Seek created");
    seeking = true;
  }

  void handleSeekMatch(MsgData data) {
    log.info("Seek matched");
    seeking = false;
  }

  void cancelSeek() {
    send(ClientMsg.cancelSeek);
  }

  void handleSeekCancelled(MsgData data) {
    log.info("Seek cancelled");
    seeking = false;
  }

  void newChallenge({MsgData? data}) {
    send(ClientMsg.newChallenge, data: { fieldData : data ?? {} });
  }

  void cancelChallenge(String id) {
    send(ClientMsg.cancelChallenge, data: { fieldChallengeID : id });
  }

  void acceptChallenge(String id) {
    send(ClientMsg.acceptChallenge, data: { fieldChallengeID : id });
  }

  String challengeLink(String id) {
    final base = kIsWeb ? "${Uri.base.origin}${Uri.base.path}" : (webBaseUrl ?? "");
    return "$base?challenge=$id";
  }

  /// Override to customize what happens when the server confirms a new challenge.
  void onChallengeCreated(Challenge c) {
    final link = challengeLink(c.id);
    Clipboard.setData(ClipboardData(text: link));
    ZugDialogs.popup("Challenge link copied to clipboard:\n$link");
  }

  bool handleChallengeCreated(MsgData data) {
    final c = Challenge.fromData(data);
    challenges[c.id] = c;
    onChallengeCreated(c);
    return true;
  }

  bool handleChallengeClosed(MsgData data) { //accepted, cancelled or expired
    challenges.remove(data[fieldChallengeID] ?? data[fieldChallenge]?[fieldChallengeID]);
    return true;
  }

  bool handleChallengeInfo(MsgData data) => false; //consumed by offerChallenge() via send(responseType: ...)

  /// Looks up a challenge from a link and, if it's still open, asks whether to accept it.
  Future<void> offerChallenge(String id) async {
    final raw = await send(ClientMsg.viewChallenge, data: { fieldChallengeID : id }, responseType: ServMsg.challengeInfo);
    if (raw is! String || raw.isEmpty) {
      ZugDialogs.popup("That challenge is no longer available");
      return;
    }
    final c = Challenge.fromData(jsonDecode(raw)[fieldData]);
    if (c.creator?.eq(userName) ?? false) {
      ZugDialogs.popup("That's your own challenge link - send it to someone else!");
    }
    else if (await ZugDialogs.confirm("Accept challenge from ${c.creator?.name ?? 'someone'}?")) {
      acceptChallenge(id);
    }
  }

  void joinArea(String id) {
    areaCmd(ClientMsg.joinArea,id: id);
  }

  void partArea() {
    areaCmd(ClientMsg.partArea);
  }

  void startArea() {
    areaCmd(ClientMsg.startArea);
  }

  void handleCmdMsg(List<String> msgs) {
    if (msgs.isNotEmpty) {
      if (msgs.first == "!srv") send(ClientMsg.updateServ);
    }
  }

  Area getOrCreateArea(MsgData? data) { //print("GetOrCreateArea: $data");
    final area = areas.putIfAbsent(data?[fieldAreaID] ?? noAreaID, () { //print(areas.keys); print("Adding area: $data");
      return createArea(data);
    });
    if (data != null) area.updatePhase(data);
    return area;
  }

  Future<dynamic> areaCmd(Enum cmd, { String? id, MsgData data = const {}, Enum? responseType, int timeout = 5000}) {
    if (data.isEmpty) {
      return send(cmd,data: { fieldAreaID : id ??  currentArea.id}, responseType: responseType, timeout: timeout);
    } else {
      Map<String,dynamic> args = Map<String,dynamic>.from(data);
      args[fieldAreaID] = id ?? currentArea.id;
      return send(cmd,data:args, responseType: responseType, timeout: timeout);
    }
  }

  void switchArea(Area? area, {obs = true, update = true}) {
    if (area != null) {
      currentArea = area;
      if (currentArea.exists && area != noArea) {
        if (obs) send(ClientMsg.obs,data:{fieldAreaID : currentArea.id});
        if (update) send(ClientMsg.updateArea,data:{fieldAreaID : area.id});
      }
    }
  }

  void switchAreaID(String? id, {unObs = true}) {
    final target = areas[id ?? noAreaID] ?? noArea;
    if (identical(target, currentArea)) return;        // same object, not just same ID
    final leaving = currentArea;
    if (unObs && leaving != noArea && leaving.exists && identical(areas[leaving.id], leaving)) {
      send(ClientMsg.unObs, data: {fieldAreaID: leaving.id});
    }
    if (target == noArea) {
      currentArea = noArea;
      update();
    } else {
      switchArea(target);
    }
    log.info("Switched to area: ${currentArea.id}");
  }

  void handleMsg(dynamic msg) {
    if (msg is String) {
      msgQueue.add(msg);
      _drainQueue();            // no-op if already running
    }
  }

  Future<void> _drainQueue() async {
    if (_draining) return;
    _draining = true;
    try {
      while (msgQueue.isNotEmpty) {
        try {
          await processNextMsg();
        } catch (e, st) {
          log.severe("Error processing message: $e\n$st"); // one bad msg shouldn't kill the loop
        }
        await Future.delayed(Duration.zero); // optional: let the UI render between messages
      }
    } finally {
      _draining = false;
    }
  }

  Future<Enum> processNextMsg() async {
    final msg = msgQueue.removeFirst();
    if (showServMess || (getOption(ZugClientOpt.debug)?.getBool() ?? false)) {
      log.info("Incoming msg: $msg"); //print(msg); print(""); print("***"); print("");
    }
    else {
      log.fine("Incoming msg: $msg");
    }
    final json = jsonDecode(msg);
    String type = json[fieldType]; //logMsg("Handling: $type");
    Enum funEnum = _functionMap.keys.singleWhere((element) => element.name == type, orElse: () => ClientMsg.none);
    Function? fun = _functionMap[funEnum];
    if (fun != null) {
      final result = fun(json[fieldData]);
      if (result is! bool || result) notifyListeners();
      if (awaiting(funEnum)) {
        log.info("Received response: ${funEnum.name}");
        _waitMap[funEnum]!.complete(msg);
        _waitMap.remove(funEnum);
      }
    } else {
      log.warning("Function not found: $type");
    }
    return funEnum;
  }

  void handleNoFun(MsgData ergh) {
    log.warning("Ergh");
  }

  bool handlePing(MsgData data) {
    send(ClientMsg.pong);
    return false;
  }

  void handleVersion(MsgData data) { //print(data);
    serverVersion = data[fieldMsg];
  }

  void handleObs(MsgData data) {
    log.info("Observing: ${data[fieldAreaID]}");
  }

  void handleUnObs(MsgData data) {
    log.info("No longer observing: ${data[fieldAreaID]}");
  }

  bool handleCreateArea(MsgData data) { //print("Created Area: $data"); //TODO: create defaultJoin property?
    return true;
  }

  //TODO: this only works if occupant doesn't exist?!
  bool handleUpdateOccupant(data) { log.fine("Occupant update: $data");
    Area area = getOrCreateArea(data);
    area.occupantMap.putIfAbsent(UniqueName.fromData(data[fieldUser]), () => data);
    return true;
  }

  bool handleNewPhase(MsgData data) {
    getOrCreateArea(data).updatePhase(data);
    return true;
  }

  void handleUpdateServ(MsgData data) {
    handleUpdateMessages(data,serv: true);
  }

  void handleUpdateArea(MsgData data) { log.fine("Update Area: $data");
    Area area = getOrCreateArea(data);
    handleUpdateOccupants(data,area : area); //TODO: why use named argument?
    handleUpdateOptions(data,area : area);
    handleUpdateMessages(data, area: area);
    area.updatePhase(data);
    area.updateArea(data);
  }

  bool handleUpdateOccupants(MsgData data, {Area? area}) {
    return updateOccupants(area ?? getOrCreateArea(data),data);
  }

  bool handleUpdateOptions(MsgData data, {Area? area}) { //print("Options: $data");
    if (data[fieldOptions] != null) {
      area = area ?? getOrCreateArea(data);
      Map<String,dynamic> optionList = data[fieldOptions] as Map<String,dynamic>;
      area.options.clear(); //print(optionList.keys);
      for (String field in optionList.keys) { //print ("key: $field");print(optionList[field].toString());
        area.options[field] = ZugOption.fromJson(optionList[field]);
      }
      return true;
    }
    return false;
  }

  void handleUpdateMessages(MsgData data, {Area? area, bool serv = false}) {
    if (data[fieldMsgHistory] != null) {
      if (serv) {
        messages.messages.clear(); //print("Message History: ${data[fieldMsgHistory]}");
        for (MsgData msg in data[fieldMsgHistory]) {
          messages.addZugMsg(msg[fieldZugMsg]);
        }
      }
      else {
        area = area ?? getOrCreateArea(data);
        area.messages.messages.clear(); //print("Message History: ${data[fieldMsgHistory]}");
        for (MsgData msg in data[fieldMsgHistory]) {
          area.messages.addZugMsg(msg[fieldZugMsg]);
        }
      }
    }
  }

  void addAreaMsg(String msg, String id, {hidden = false, Color? color, err = false}) {
    handleAreaMsg({
      fieldMsg : msg,
      fieldAreaID : id,
      fieldHidden : hidden,
      fieldColor: color,
      fieldError: err
    },color: color);
  }

  bool handleAreaMsg(MsgData data, {Area? area, Color? color, err = false}) { //print(data);
    area = area ?? getOrCreateArea(data);
    area.messages.addMessage(data, color: color, err: err);
    return true;
  }

  void addServMsg(String msg, {hidden = false, Color? color, err = false, console = true}) {
    handleServMsg({
      fieldMsg : msg,
      fieldHidden : hidden,
      color: color,
      err: err,
      console: console
    });
  }

  bool handleServMsg(data, {Color? color, err = false, console = true}) {
    final msg = messages.addMessage(data, color: color, err: err);
    if (console) log.info("Server Msg: ${msg.message}");
    return true;
  }

  bool handlePrivMsg(MsgData data) { //print("Private message from: ${data[fieldUser]}");
    addServMsg("Private Message from ${UniqueName.fromData(data[fieldUser])}: ${data[fieldMsg]}");
    return true;
  }

  bool handleRoomMsg(MsgData data, {Color? color, err = false}) {
    currentArea.currentRoom?.messages.addMessage(data, err: err);
    return true;
  }

  bool handleGenericMsg(MsgData data, {Color? color, hidden = false, err = false}) {
    switch(chatScope.value) {
      case MessageScope.room: handleRoomMsg(data, color: color, err: err); break;
      case MessageScope.area: handleAreaMsg(data, color: color, err: err); break;
      case MessageScope.server: handleServMsg(data, color: color, err: err); break;
    }
    return true;
  }

  bool handleErrorMsg(MsgData data) {
    if (errPopup) {
      ZugDialogs.popup("Error: ${data[fieldMsg]}");
      return true;
    }
    return handleGenericMsg(data, err: true);
  }

  bool handleAlertMsg(MsgData data) {
    ZugDialogs.popup("Alert: ${data[fieldMsg]}");
    return true;
  }

  void handleJoin(MsgData data) { //print("Joining: $data");
    handleUpdateArea(data);
    switchAreaID(data[fieldAreaID]);
    addServMsg("Joining: ${currentArea.id}");
    chatScope.value = MessageScope.area;
  }

  void handlePart(MsgData data) { //print("Parting: $data");
    addServMsg("Leaving: ${data[fieldAreaID]}");
    switchAreaID(noAreaID);
  }

  void handleStart(MsgData data, {autoSwitch = true}) {
    handleUpdateArea(data);
    if (autoSwitch) switchAreaID(data[fieldAreaID]);
    addServMsg("Starting: ${currentArea.id}");
    gotoPage(PageType.main);
  }

  bool handleAreaList(MsgData data) { //print("Area List: $data");
    for (Area area in areas.values) {
      if (area != noArea) area.exists = false;
    }
    for (var areaData in data[fieldAreas]) {
      Area a = getOrCreateArea(areaData);
      a.exists = true;
      updateOccupants(a,areaData);
      //a.updateArea(areaData); //TODO: why was this commented out?
    }
    areas.removeWhere((key, value) => !value.exists);
    if (currentArea != noArea && !currentArea.exists) {
      currentArea = noArea;
    }
    return true;
  }

  bool handleUpdateAreaList(MsgData data) { //print("Area List Update: ${data["update_type"]},${data[fieldArea][fieldPhase]}");
    Area area = getOrCreateArea(data[fieldArea]);
    if (data[fieldAreaChange] == AreaChange.created.name) {
      area.exists = true;
      updateOccupants(area,data[fieldArea]);
    }
    else if (data[fieldAreaChange] == AreaChange.deleted.name) { //print("Removing: ${area.title}");
      areas.remove(area.id);
      if (currentArea.id == area.id) {
        switchAreaID(noAreaID);
        if (currentPage == PageType.main && switchback) gotoPage(PageType.lobby);
      }
    }
    else if (data[fieldAreaChange] == AreaChange.updated.name) {
      updateOccupants(area,data[fieldArea]);
    }
    area.updatePhase(data[fieldArea]);
    return true;
  }

  bool updateOccupants(Room room, MsgData data) {
    bool b = room.updateOccupants(data); //if (!b || !room.occupantMap.keys.any((uname) => uname.eq(userName))) switchArea(noAreaTitle); //ergh, probably bad idea
    return b;
  }

  void handleResponseRequest(MsgData data) {
    ValueNotifier<bool?> canceller = ValueNotifier<bool?>(null);
    dialogTracker[data[fieldResponseType]] = canceller;
  }

  void handleCancelledRequest(MsgData data) {
    dialogTracker[data[fieldResponseType]]?.value = false;
    dialogTracker.remove(data[fieldResponseType]);
  }

  void handleCompletedRequest(MsgData data) {
    dialogTracker[data[fieldResponseType]]?.value = true;
    dialogTracker.remove(data[fieldResponseType]);
  }

  void checkRedirect(String host) {
    checkRedirectOauth(OauthClient(host,modelName));
  }

  //TODO: generalize
  void checkRedirectOauth(OauthClient oauthClient) {
    if (!kIsWeb) return;
    final params = Uri.base.queryParameters;
    String code = params["code"]?.toString() ?? "";

    if (code.isNotEmpty) {
      pendingLink = _linkFromState(params["state"]); //the link we sent through the OAuth round trip, if any
      autoLog = true;
      authenticating = true;
      html.window.history.pushState(null, 'home', Uri.base.path);
      log.info("Redirecting login...");
      oauthClient.decode(code, handleAuthClient);
    }
    else {
      pendingLink = _linkFromUrl(params);
      if (pendingLink != null) {
        autoLog = true;
        html.window.history.pushState(null, 'home', Uri.base.path);
        log.info("Launch link: $pendingLink"); //autoLogin();
      }}
  }

  MapEntry<String,String>? _linkFromUrl(Map<String,String> params) {
    for (final e in params.entries) {
      if (e.value.isNotEmpty && linkHandlers.containsKey(e.key)) return e;
    }
    return null;
  }

  //OAuth's "state" parameter is echoed back untouched, which makes it a tidy way to carry a link across the login redirect
  String? _linkToState(MapEntry<String,String>? link) => link == null ? null : "${link.key}:${link.value}";

  MapEntry<String,String>? _linkFromState(String? state) {
    final i = state?.indexOf(":") ?? -1;
    if (state == null || i < 1) return null;
    final key = state.substring(0, i);
    return linkHandlers.containsKey(key) ? MapEntry(key, state.substring(i + 1)) : null;
  }


  void autoLogin() {
    autoLog = true;
    LoginType logType = defLogType;
    String? prevLogType = prefs?.getString(fieldLoginType);
    for (LoginType lt in LoginType.values) {
      if (lt.name == prevLogType) logType = lt; //lt != LoginType.none &&
    }
    // Pass existing token if available
    String? existingToken = authClient?.credentials.accessToken;
    login(logType, token: existingToken?.isNotEmpty == true ? existingToken : null);
  }

  void authenticate(OauthClient oauthClient) {
    log.info("Authenticating");
    authenticating = true;
    oauthClient.authenticate(handleAuthClient, state: _linkToState(pendingLink));
  }

  void handleAuthClient(oauth2.Client? client) {
    log.info("Handling auth client...");
    authClient = client;
    authenticating = false;
    if (!isLoggedIn) { //TODO: handle other login types
      login(LoginType.lichess, token: authClient?.credentials.accessToken);
    }
  }

  bool handleLogin(MsgData data) { //TODO: create login dialog?
    id = data[fieldUserID]; log.info("Connection ID: $id");
    if (!autoLog && loginType != null) {
      login(loginType);
    }
    return false;
  }

  void login(LoginType? lt, {String? token}) { //autoLog = false;
    if (isConnected) {
      loginType = lt ?? LoginType.none;
      prefs?.setString(fieldLoginType, loginType?.name ?? "none");
      if (loginType == LoginType.lichess) {
        if (token != null) {
          log.info("Logging in with lichess token");
          send(ClientMsg.login, data: { fieldLoginType: LoginType.lichess.name, fieldToken : token });
        }
        else {
          authenticate(OauthClient("lichess.org", modelName));
        }
      } else if (loginType == LoginType.google) {
        if (token != null) {
          send(ClientMsg.login, data: { fieldLoginType: LoginType.google.name, fieldToken : token });
        } else {
          signInWithGoogle().then((cred) async {
            String? idToken = await cred.user?.getIdToken();
            login(LoginType.google,token: idToken);
          });
        }
      } else if (loginType == LoginType.none) {
        log.info("Logging in as guest");
        send(ClientMsg.login, data: { fieldLoginType: LoginType.none.name });
      }
      notifyListeners();
    }
    else {
      ZugDialogs.popup("Not connected to server");
    }
  }

  Future<UserCredential> signInWithGoogle() async {
    // Create a new provider
    GoogleAuthProvider googleProvider = GoogleAuthProvider();
    // googleProvider.addScope('https://www.googleapis.com/auth/contacts.readonly');
    googleProvider.setCustomParameters({'login_hint': 'user@example.com'});

    // Once signed in, return the UserCredential
    return await FirebaseAuth.instance.signInWithPopup(googleProvider);

    // Or use signInWithRedirect
    // return await FirebaseAuth.instance.signInWithRedirect(googleProvider);
  }

  void update() {
    notifyListeners();
  }

  void connect()  {
    String address = getWebSockAddress();
    log.info("Connecting to $address");
    sock = ZugSock(address,connected,handleMsg,disconnected);
  }

  bool isAuthenticated() {
    return authClient?.credentials.accessToken.isNotEmpty ?? false;
  }

  void connected() { log.info("Connected!");
  isConnected = true;
  if (autoLog) autoLogin();
  }

  void disconnected() {
    isConnected = false; isLoggedIn = false;
    log.info("Disconnected: $userName");
    tryReconnect();
  }

  void tryReconnect() {
    ZugDialogs.popup("Disconnected - click to reconnect").then((ok) { connect(); });
  }

  Future<bool> loggedIn(MsgData data) async {
    log.info("Logged in: ${data.toString()}");
    userName = UniqueName.fromData(data);
    isLoggedIn = true;
    final link = pendingLink;
    pendingLink = null;
    if (link != null) await linkHandlers[link.key]?.call(link.value);
    gotoPage(PageType.lobby);
    return true;
  }

  Future<bool> confirmGoto(String title) async {
    return await ZugDialogs.confirm("Join $title ?");
  }

  bool loggedOut(MsgData data) {
    log.info("Logged out: $userName");
    isLoggedIn = false;
    ZugDialogs.popup("Logged out - click to log back in").then((ok) { login(loginType); });
    return true;
  }

  Future<dynamic> send(Enum type, { var data = "", Enum? responseType, int timeout = 5000}) {
    if (showServMess || (getOption(ZugClientOpt.debug)?.getBool() ?? false)) log.info("Sending: $type, $data");
    if (noServer) {
      log.fine("Sending: ${type.toString()} -> ${data.toString()}");
    }
    else if (isConnected && sock != null) {
      if (responseType != null) {
        log.info("Requesting response: ${responseType.name}");
        _waitMap.putIfAbsent(responseType, () => Completer());
      }
      sock!.send(jsonEncode( { fieldType: type.name, fieldData: data } ) );
    }
    else {
      tryReconnect();
    }
    return _waitMap[responseType]?.future.timeout(Duration(milliseconds: timeout),onTimeout: () => "") ?? Future.value("");
  }

  String getDomain() {
    if (!localServer) {
      return domain;
    } else if (!kIsWeb && Platform.isAndroid) {
      return "10.0.2.2";
    } else {
      return "localhost";
    }
  }

  String getWebSockAddress() {
    StringBuffer sBuff = StringBuffer(localServer ? "ws://" : "wss://");
    sBuff.write(getDomain());
    if (javalinServer) {
      sBuff.write(localServer ? ":$port/$remoteEndpoint" : "/$remoteEndpoint");
    } else {
      sBuff.write(localServer ? ":$port" : "/$remoteEndpoint");
    }
    return sBuff.toString();
  }

  void deleteToken() {
    if (authClient?.credentials.accessToken.isNotEmpty ?? false) {
      OauthClient(userName?.source.url ?? "error.com", modelName).deleteToken(authClient?.credentials.accessToken);
      authClient = oauth2.Client(oauth2.Credentials(""));
      if (kIsWeb) {
        ZugDialogs.popup("Token deleted, reload page to login again");
      } else {
        ZugDialogs.popup("Token deleted, restart app to login again");
      }
    }
  }

  void loadOptions(List<(Enum, ZugOption)> list) {
    for (var option in list) {
      try {
        final key = option.$1.name;
        final defOpt = option.$2;
        final optionPref = prefs?.getString(optPrefix + key);

        if (optionPref == null) {
          setOption(key, defOpt);
        } else {
          final loadedOpt = ZugOption.fromJson(jsonDecode(optionPref));

          // If enum, rehydrate by creating a new option with a valid enum value
          if (loadedOpt.enums != null && defOpt.zugVal.getType() == ValType.enumeration) {
            final correctedVal = defOpt.enums!.firstWhere(
                  (name) => name == loadedOpt.getVal(),
              orElse: () => defOpt.enums!.first,
            );
            _options[key] = defOpt.fromValue(correctedVal);
          } else {
            _options[key] = loadedOpt;
          }
        }
      } catch (e) {
        log.info("Error parsing: $option -> $e");
      }
    }
  }


  ZugOption? getOption(Enum key) => _options[key.name];

  Map<String, ZugOption> getOptions() => _options;

  /// Generic edit that works for any type
  void editOption(Enum key, dynamic val) {
    final option = getOption(key);
    if (option == null) return;
    // If enum, ensure it's a valid choice from registered values
    if (option.enums != null) {
      final strVal = val.toString();
      final validVal = option.enums!.contains(strVal) ? strVal : option.enums!.first;
      setOptionFromEnum(key, option.fromValue(validVal));
    } else {
      setOptionFromEnum(key, option.fromValue(val));
    }
  }

  void setOption(String key, ZugOption option) {
    _options[key] = option;
    prefs?.setString(optPrefix + key, jsonEncode(option.toJson()));

    // Audio hooks (optional)
    for (AudioOpt opt in AudioOpt.values) {
      if (key == opt.name) {
        updateAudio(opt);
        return;
      }
    }
  }

  void setOptionFromEnum(Enum key, ZugOption option) {
    setOption(key.name, option);
  }

  void updateAudio(AudioOpt opt) {
    if (opt == AudioOpt.musicVol) {
      trackPlayer.setVolume(getMusicVolume()/100.0);
    }
    else if (opt == AudioOpt.music) {
      if (musicCheck()) {
        if (_currentShuffle.shuffling) {
          startShuffle();
        } else {
          trackPlayer.resume();
        }
      } else {
        trackPlayer.pause();
      }
    }

  }

  Future<void> startShuffle({int? initialTrack, String? prefix, String? format, bool override = true}) async {
    if (!_currentShuffle.shuffling || override) {
      _currentShuffle = ShuffleInfo(shuffling: true,
          prefix: prefix ?? _currentShuffle.prefix,
          format: format ?? _currentShuffle.format);
      log.info("Shuffling: $_currentShuffle");
      while (_currentShuffle.shuffling && await playRandomTrack(forceTrack: initialTrack)) {
        initialTrack = null;
      }
      log.info("Finished shuffle");
    }
  }

  void stopShuffle() {
    _currentShuffle.shuffling = false; trackPlayer.stop();
  }

  Future<bool> playRandomTrack({ShuffleInfo? shuffInfo, int? forceTrack}) async {
    ShuffleInfo info = shuffInfo ?? _currentShuffle;
    info.currentTrack = forceTrack ?? await info.getRandomTrack();
    return playAudio(AssetSource('audio/tracks/${info.prefix}${info.currentTrack}${info.format}'));
  }

  //returns true when track completes, false when stopped or no sound
  Future<bool> playAudio(AssetSource src, {bool clip = false, bool? pauseCurrentTrack, bool? resumeCurrentTrack}) async {
    bool pauseTrack = pauseCurrentTrack ?? clip; //weird behavior if clip = false and pauseCurrentTrack = true?
    bool resumeTrack = resumeCurrentTrack ?? pauseTrack;
    Completer<bool> completer = Completer();
    Source? prevSrc;
    PlayerState prevState = trackPlayer.state;
    if (!clip && prevState == PlayerState.playing || prevState == PlayerState.paused) {
      prevSrc = trackPlayer.source;
    }
    if (clip ? soundCheck() : musicCheck()) {
      if (pauseTrack) {
        await trackPlayer.pause();
      } else {
        if (!clip) await trackPlayer.stop();
      }
      AudioPlayer player = clip ? clipPlayer : trackPlayer;
      StreamSubscription<void>? sub;
      sub = player.onPlayerStateChanged.listen((state) async {
        log.fine("Audio State: $state, clip: $clip, src: ${player.source.toString()}, prev: ${prevSrc?.toString()}");
        if (state == PlayerState.completed) {
          if (resumeTrack) {
            await prevSrc?.setOnPlayer(trackPlayer);
            if (musicCheck()) await trackPlayer.resume();
          }
          completer.complete(true); sub?.cancel();
        }
        else if (state == PlayerState.stopped || state == PlayerState.disposed) {
          completer.complete(false); sub?.cancel();
        }
      });
      player.play(src);
    }
    else {
      completer.complete(false);
    }
    return completer.future;
  }

  bool musicCheck() => getOption(AudioOpt.music)?.getBool() ?? false;
  bool soundCheck() => getOption(AudioOpt.sound)?.getBool() ?? false;
  num getMusicVolume() => getOption(AudioOpt.musicVol)?.getNum() ?? 50;
  num getSoundVolume() => getOption(AudioOpt.soundVol)?.getNum() ?? 50;

  void setHelpMode(bool b) {
    helpMode = b;
    notifyListeners();
  }

  bool isGuest() => userName?.source == LoginType.none;

  List<String> getSortedAreaTitles() {
    List<String> sortedTitles = areas.keys.where((key) => key != noAreaTitle).toList();
    sortedTitles.sort((a,b) => areas[a]!.compareTo(areas[b]!));
    return sortedTitles;
  }
}

//extension StrComp on Enum { bool eq(dynamic s) { return (s is String) ? name == s : false; } }
package server;

import Client.ClientData;
import Types.Config;
import Types.FlashbackItem;
import Types.Message;
import Types.Permission;
import Types.PlayerType;
import Types.RoomConfigEntry;
import Types.RoomInfo;
import Types.ServerConfig;
import Types.UserList;
import Types.VideoItem;
import Types.WsEvent;
import haxe.Json;
import haxe.Timer;
import js.node.Crypto;
import js.node.http.IncomingMessage;
import js.node.url.URL;
import js.npm.ws.WebSocket;
import json2object.ErrorUtils;
import json2object.JsonParser;
import server.cache.Cache;
import server.twitch.TwitchRoomChat;
import sys.FileSystem;
import sys.io.File;
import utils.macro.Macro;

class Room {
	static inline var VIDEO_START_MAX_DELAY = 3000;
	static inline var VIDEO_SKIP_DELAY = 1000;
	static inline var FLASHBACKS_COUNT = 50;
	static inline var FLASHBACK_DIST = 30;
	static inline var EMPTY_ROOM_CALLBACK_DELAY = 5000;

	final main:Main;

	public final slug:String;
	public final isPermanent:Bool;
	/** True for the first configured room; owns global cache state in its state.json **/
	public final isDefault:Bool;
	public final roomDir:String;
	public final logger:Logger;
	public final clients:Array<Client> = [];

	public var entry:RoomConfigEntry;
	/** Unix time (ms) since room became empty, `0` when occupied **/
	public var emptySince = 0.0;

	/** Twitch chat mirror, only set for rooms with `type == "twitch"` **/
	public var twitchChat(default, null):Null<TwitchRoomChat>;

	final statePath:String;
	final freeIds:Array<Int> = [];
	#if !display
	final wsEventParser = new JsonParser<WsEvent>();
	#end
	final videoList = new VideoList();
	final videoTimer = new VideoTimer();
	final messages:Array<Message> = [];
	final flashbacks:Array<FlashbackItem> = [];
	/**
		Stop video timer after `EMPTY_ROOM_CALLBACK_DELAY` in case
		if server loses connection to all clients for a moment.

		This allows seamless reconnection without rewinds
		to stopped server time.
	**/
	var emptyRoomCallbackTimer:Null<Timer>;
	var isServerPause = false;

	// Forwarders to process-level state so moved upstream code keeps compiling as-is
	var config(get, never):ServerConfig;

	inline function get_config():ServerConfig return main.config;

	var userList(get, never):UserList;

	inline function get_userList():UserList return main.userList;

	var cache(get, never):Cache;

	inline function get_cache():Cache return main.cache;

	var isNoState(get, never):Bool;

	inline function get_isNoState():Bool return main.isNoState;

	var globalIp(get, never):String;

	inline function get_globalIp():String return main.globalIp;

	var localIp(get, never):String;

	inline function get_localIp():String return main.localIp;

	var port(get, never):Int;

	inline function get_port():Int return main.port;

	var playersCacheSupport(get, never):Array<PlayerType>;

	inline function get_playersCacheSupport():Array<PlayerType> {
		return main.playersCacheSupport;
	}

	inline function clientIp(req:IncomingMessage):String return main.clientIp(req);

	public function new(main:Main, entry:RoomConfigEntry, isDefault = false) {
		this.main = main;
		this.entry = entry;
		slug = entry.slug;
		isPermanent = entry.permanent ?? false;
		this.isDefault = isDefault;
		roomDir = '${main.roomsDir}/$slug';
		statePath = '$roomDir/state.json';
		logger = new Logger('$roomDir/logs', 10, main.verbose);
		emptySince = Date.now().getTime();
		// no external connections for stateless (test) instances
		if (entry.type == "twitch" && entry.twitchChannel != null && !isNoState) {
			twitchChat = new TwitchRoomChat(this, entry.twitchChannel);
		}
	}

	public function getRoomInfo():RoomInfo {
		return {
			slug: slug,
			type: entry.type,
			name: entry.name ?? slug,
			twitchChannel: entry.twitchChannel,
			isUnlisted: entry.isUnlisted,
			hasPassword: entry.passwordHash != null,
		}
	}

	/** Stops room timers so an empty room can be dropped from memory. **/
	public function dispose():Void {
		saveState();
		logger.saveLog();
		emptyRoomCallbackTimer?.stop();
		waitVideoStart?.stop();
		videoTimer.stop();
		twitchChat?.stop();
	}

	public function saveState():Void {
		if (isNoState) return;
		trace('Saving room $slug state...');
		Utils.ensureDir(roomDir);
		final json = Json.stringify(getCurrentState(), "\t");
		File.saveContent(statePath, json);
	}

	function getCurrentState():ServerState {
		return {
			videoList: videoList.getItems(),
			isPlaylistOpen: videoList.isOpen,
			itemPos: videoList.pos,
			messages: messages,
			timer: {
				time: videoTimer.getTime(),
				paused: videoTimer.isPaused()
			},
			flashbacks: flashbacks,
			cachedFiles: isDefault ? cache.getCachedFiles() : [],
			twitchHistory: twitchChat?.getHistory()
		}
	}

	public function loadState():Void {
		if (isNoState) return;
		if (!FileSystem.exists(statePath)) return;
		trace('Loading room $slug state...');
		final state:ServerState = Json.parse(File.getContent(statePath));
		state.flashbacks ??= [];
		state.cachedFiles ??= [];

		videoList.setItems(state.videoList);
		videoList.isOpen = state.isPlaylistOpen;
		videoList.setPos(state.itemPos);

		messages.resize(0);
		for (message in state.messages) messages.push(message);

		flashbacks.resize(0);
		for (flashback in state.flashbacks) flashbacks.push(flashback);

		if (isDefault) cache.setCachedFiles(state.cachedFiles);

		if (state.twitchHistory != null) twitchChat?.setHistory(state.twitchHistory);

		videoTimer.start();
		videoTimer.setTime(state.timer.time);
		videoTimer.pause();
	}

	public function replayLog(events:Array<ServerEvent>):Void {
		final timer = new Timer(1000);
		timer.run = () -> {
			if (events.length == 0) {
				timer.stop();
				return;
			}
			final e = events.shift();
			switch (e.event.type) {
				case Connected:
					if (clients.getByName(e.clientName) == null) {
						final ws:Dynamic = {send: () -> {}};
						final id = freeIds.length > 0 ? freeIds.shift() : clients.length;
						final client = new Client(ws, null, id, e.clientName, e.clientGroup);
						ws.ping = () -> client.isAlive = true;
						clients.push(client);
					}
					onMessage(clients.getByName(e.clientName), e.event, true);
				case Login:
					final name = e.event.login.clientName;
					final hash = e.event.login.passHash;
					if (hash != null && !userList.admins.exists(a -> a.name == name)) {
						e.event.login.passHash = null;
					}
					onMessage(clients.getByName(e.clientName), e.event, true);
				default:
					onMessage(clients.getByName(e.clientName), e.event, true);
			}
		}
	}

	function randomUuid():String {
		return (Crypto : Dynamic).randomUUID();
	}

	function getUrlUuid(link:String):Null<String> {
		try {
			if (link.startsWith('/')) link = 'http://127.0.0.1$link';
			final url = new URL(link);
			return url.searchParams.get("uuid");
		} catch (e) {
			return null;
		}
	}

	public function onConnect(ws:WebSocket, req:IncomingMessage):Void {
		if (entry.passwordHash == null) {
			acceptClient(ws, req);
			return;
		}
		// hold the connection until the room password matches
		var authed = false;
		final request:WsEvent = {
			type: RoomPasswordRequest,
			roomPasswordRequest: {
				salt: config.salt
			}
		};
		ws.send(Main.jsonStringify(request), null);
		ws.on("message", (data:js.node.Buffer) -> {
			if (authed) return;
			final obj = wsEventParser.fromJson(data.toString());
			if (wsEventParser.errors.length > 0) return;
			if (obj.type != RoomPassword) return;
			if (obj.roomPassword != null && obj.roomPassword.passHash == entry.passwordHash) {
				authed = true;
				acceptClient(ws, req);
				return;
			}
			final retry:WsEvent = {
				type: RoomPasswordRequest,
				roomPasswordRequest: {
					salt: config.salt,
					isWrong: true
				}
			};
			ws.send(Main.jsonStringify(retry), null);
		});
	}

	function acceptClient(ws:WebSocket, req:IncomingMessage):Void {
		final uuid = getUrlUuid(req.url) ?? randomUuid();
		final oldClient = clients.find(client -> client.uuid == uuid);
		if (oldClient != null) {
			send(oldClient, {type: KickClient});
			onMessage(oldClient, {type: Disconnected}, true);
		}

		final ip = clientIp(req);
		final id = freeIds.length > 0 ? freeIds.shift() : clients.length;
		final name = 'Guest ${id + 1}';
		trace(Date.now().toString(), '$name connected to $slug ($ip)');
		final isAdmin = config.localAdmins && req.socket.localAddress == ip;
		final client = new Client(ws, req, id, name, 0);
		client.uuid = uuid;
		client.isAdmin = isAdmin;
		attachTwitchIdentity(client, req);
		clients.push(client);
		emptySince = 0;
		twitchChat?.onOccupancyChanged(clients.length);
		ws.on("pong", () -> client.isAlive = true);
		onMessage(client, {
			type: Connected
		}, true);

		ws.on("message", (data:js.node.Buffer) -> {
			final obj = wsEventParser.fromJson(data.toString());
			if (wsEventParser.errors.length > 0 || noTypeObj(obj)) {
				final line = 'Wrong request for type "${obj.type}":';
				final errorLines = ErrorUtils.convertErrorArray(wsEventParser.errors);
				final errors = '$line\n$errorLines';
				trace(errors);
				serverMessage(client, errors);
				return;
			}
			onMessage(client, obj, false);
		});

		ws.on("close", err -> {
			onMessage(client, {
				type: Disconnected
			}, true);
		});
	}

	/** Uses the Twitch session (cookie on the upgrade request) as identity. **/
	function attachTwitchIdentity(client:Client, req:IncomingMessage):Void {
		final found = main.twitchAuth.getSessionFromReq(req) ?? return;
		final session = found.session;
		client.twitchSessionId = found.id;
		client.twitchUserId = session.userId;
		client.twitchDisplayName = session.displayName;
		client.color = session.color;
		client.avatar = session.avatar;
		var name = session.displayName;
		if (isBadClientName(name.toLowerCase())) name = session.login;
		var unique = name;
		var i = 2;
		while (clients.exists(c -> c.name.toLowerCase() == unique.toLowerCase())) {
			unique = '$name-$i';
			i++;
		}
		if (!isBadClientName(unique.toLowerCase())) {
			client.name = unique;
			client.isUser = true;
		}
	}

	function noTypeObj(data:WsEvent):Bool {
		if (data.type == GetTime) return false;
		if (data.type == Flashback) return false;
		if (data.type == TogglePlaylistLock) return false;
		if (data.type == UpdatePlaylist) return false;
		if (data.type == Logout) return false;
		if (data.type == Dump) return false;
		// check if request has same field as type value
		final t:String = cast data.type;
		final t = t.charAt(0).toLowerCase() + t.substr(1);
		return js.Syntax.strictEq(Reflect.field(data, t), null);
	}

	function onMessage(client:Client, data:WsEvent, internal:Bool):Void {
		logger.log({
			clientName: client.name,
			clientGroup: client.group.toInt(),
			event: data,
			time: Date.now().toString()
		});
		switch (data.type) {
			case Connected:
				if (!internal) return;
				emptyRoomCallbackTimer?.stop();
				if (clients.length == 1 && videoList.length > 0) {
					if (!isServerPause) {
						if (videoTimer.isPaused()) videoTimer.play();
					}
				}

				checkBan(client);
				send(client, {
					type: Connected,
					connected: {
						uuid: client.uuid,
						config: Macro.getTypedObject(config, Config),
						history: messages,
						isUnknownClient: true,
						clientName: client.name,
						clients: clientList(),
						videoList: videoList.getItems(),
						isPlaylistOpen: videoList.isOpen,
						itemPos: videoList.pos,
						globalIp: globalIp,
						playersCacheSupport: playersCacheSupport,
						roomInfo: getRoomInfo(),
						twitchHistory: twitchChat?.getHistory(),
						twitchUser: client.twitchDisplayName == null ? null : {
							displayName: client.twitchDisplayName,
							color: client.color ?? "",
						},
					}
				});
				sendClientListExcept(client);

			case Disconnected:
				if (!internal) return;
				trace(Date.now().toString(), 'Client ${client.name} disconnected from $slug');
				Utils.sortedPush(freeIds, client.id);
				clients.remove(client);
				twitchChat?.onOccupancyChanged(clients.length);
				sendClientList();
				if (client.isLeader) {
					if (videoList.length > 0) {
						videoTimer.pause();
						isServerPause = true;
					}
				}
				if (clients.length == 0) {
					emptySince = Date.now().getTime();
					emptyRoomCallbackTimer?.stop();
					emptyRoomCallbackTimer = Timer.delay(() -> {
						if (clients.length > 0) return;
						waitVideoStart?.stop();
						videoTimer.pause();
					}, EMPTY_ROOM_CALLBACK_DELAY);
				}
				Timer.delay(() -> {
					if (clients.exists(i -> i.name == client.name)) return;
					broadcast({
						type: ServerMessage,
						serverMessage: {
							textId: '${client.name} has left'
						}
					});
				}, 5000);

			case UpdateClients:
				sendClientList();

			case BanClient:
				if (!checkPermission(client, BanClientPerm)) return;
				final name = data.banClient.name;
				final bannedClient = clients.getByName(name) ?? return;
				if (client.name == name || bannedClient.isAdmin) {
					serverMessage(client, "adminsCannotBeBannedError");
					return;
				}
				final ip = clientIp(bannedClient.req);
				userList.bans.remove(userList.bans.find(item -> item.ip == ip));
				if (data.banClient.time == 0) {
					bannedClient.isBanned = false;
					sendClientList();
					return;
				}
				final currentTime = Date.now().getTime();
				final time = currentTime + data.banClient.time * 1000;
				if (time < currentTime) return;
				userList.bans.push({
					ip: ip,
					toDate: Date.fromTime(time)
				});
				checkBan(bannedClient);
				serverMessage(client, '${bannedClient.name} ($ip) has been banned.');
				sendClientList();

			case KickClient:
				if (!checkPermission(client, BanClientPerm)) return;
				final name = data.kickClient.name;
				final kickedClient = clients.getByName(name) ?? return;
				if (client.name != name && kickedClient.isAdmin) {
					serverMessage(client, "adminsCannotBeBannedError");
					return;
				}
				send(kickedClient, {type: KickClient});

			case Login:
				final name = data.login.clientName.trim();
				final lcName = name.toLowerCase();
				if (isBadClientName(lcName)) {
					serverMessage(client, "usernameError");
					send(client, {type: LoginError});
					return;
				}
				final hash = data.login.passHash;
				if (hash == null) {
					if (userList.admins.exists(a -> a.name.toLowerCase() == lcName)) {
						send(client, {type: PasswordRequest});
						return;
					}
				} else {
					if (userList.admins.exists(
						a -> a.name.toLowerCase() == lcName && a.hash == hash)) {
						client.isAdmin = true;
					} else {
						serverMessage(client, "passwordMatchError");
						send(client, {type: LoginError});
						return;
					}
				}
				trace(Date.now().toString(), 'Client ${client.name} logged as $name');
				client.name = name;
				client.isUser = true;
				checkBan(client);
				send(client, {
					type: data.type,
					login: {
						isUnknownClient: true,
						clientName: client.name,
						clients: clientList()
					}
				});
				sendClientListExcept(client);

			case PasswordRequest:
			case LoginError:
			case Logout:
				final oldName = client.name;
				final id = clients.indexOf(client) + 1;
				client.name = 'Guest $id';
				client.isUser = false;
				trace(Date.now().toString(), 'Client $oldName logout to ${client.name}');
				send(client, {
					type: data.type,
					logout: {
						oldClientName: oldName,
						clientName: client.name,
						clients: clientList()
					}
				});
				sendClientListExcept(client);

			case Message:
				// twitch rooms mirror the channel chat instead of app chat
				if (twitchChat != null) return;
				if (!checkPermission(client, WriteChatPerm)) return;
				var text = data.message.text.trim();
				if (text.length == 0) return;
				if (text.length > config.maxMessageLength) {
					text = text.substr(0, config.maxMessageLength);
				}
				data.message.text = text;
				data.message.clientName = client.name;
				data.message.avatar = client.avatar;
				data.message.color = client.color;
				final date = Date.now();
				final utcTime = date.getTime() + date.getTimezoneOffset() * 60 * 1000;
				final time = Date.fromTime(utcTime).toString();
				messages.push({
					text: text,
					name: client.name,
					time: time,
					avatar: client.avatar,
					color: client.color
				});
				if (messages.length > config.serverChatHistory) messages.shift();
				broadcast(data);

			case ServerMessage:
			case Progress:
			case AddVideo:
				if (isPlaylistLockedFor(client)) return;
				if (!checkPermission(client, AddVideoPerm)) return;
				if (config.totalVideoLimit != 0 && videoList.length >= config.totalVideoLimit) {
					serverMessage(client, "totalVideoLimitError");
					return;
				}
				if (config.userVideoLimit != 0 && !client.isAdmin
					&& videoList.itemsByUser(client) >= config.userVideoLimit) {
					serverMessage(client, "videoLimitPerUserError");
					return;
				}
				if (!data.addVideo.atEnd && !checkPermission(client, ChangeOrderPerm)) {
					data.addVideo.atEnd = true;
				}
				var item = data.addVideo.item;
				item.author = client.name;
				final localIpPort = '$localIp:$port';
				if (item.url.contains(localIpPort)) {
					final newUrl = item.url.replace(localIpPort, '$globalIp:$port');
					item = item.withUrl(newUrl);
				}
				if (videoList.exists(i -> i.url == item.url)) {
					serverMessage(client, "videoAlreadyExistsError");
					return;
				}

				inline function addVideo():Void {
					data.addVideo.item = item;
					videoList.addItem(item, data.addVideo.atEnd);
					broadcast(data);
					// Initial timer start if VideoLoaded is not happen
					if (videoList.length == 1) restartWaitTimer();
				}
				if (!item.doCache) {
					addVideo();
				} else {
					switch item.playerType {
						case RawType:
							cache.cacheRawVideo(client, item.url, (name) -> {
								item = item.withUrl(cache.getFileUrl(name));
								addVideo();
							});
						case YoutubeType:
							cache.cacheYoutubeVideo(client, item.url, (name) -> {
								item = item.withUrl(cache.getFileUrl(name));
								if (item.duration > 1) item.duration -= 1;
								addVideo();
							});
						case type:
							final name = '$type'.replace("Type", "");
							serverMessage(client, 'No cache support for $name player.');
							addVideo();
					}
				}

			case VideoLoaded:
				// Called if client loads next video and can play it
				if (isServerPause) return;
				prepareVideoPlayback();

			case RemoveVideo:
				if (videoList.length == 0) return;
				if (isPlaylistLockedFor(client)) return;
				if (!checkPermission(client, RemoveVideoPerm)) return;
				final url = data.removeVideo.url;
				final index = videoList.findIndex(item -> item.url == url);
				if (index == -1) return;

				final isCurrent = videoList.currentItem.url == url;
				if (isCurrent && videoTimer.getTime() > FLASHBACK_DIST) {
					saveFlashbackTime(videoList.currentItem);
				}
				videoList.removeItem(index);
				broadcast(data);
				if (isCurrent && videoList.length > 0) restartWaitTimer();

			case SkipVideo:
				if (!checkPermission(client, RemoveVideoPerm)) return;
				skipVideo(data);

			case Pause:
				if (videoList.length == 0) return;
				if (!client.isLeader) return;
				if (Math.abs(data.pause.time - videoTimer.getTime()) > FLASHBACK_DIST) {
					saveFlashbackTime(videoList.currentItem);
				}
				videoTimer.setTime(data.pause.time);
				videoTimer.pause();
				broadcast({
					type: data.type,
					pause: data.pause
				});

			case Play:
				if (videoList.length == 0) return;
				if (!client.isLeader) return;
				if (Math.abs(data.play.time - videoTimer.getTime()) > FLASHBACK_DIST) {
					saveFlashbackTime(videoList.currentItem);
				}
				videoTimer.setTime(data.play.time);
				isServerPause = false;
				videoTimer.play();
				broadcast({
					type: data.type,
					play: data.play
				});

			case GetTime:
				if (videoList.length == 0) return;
				final maxTime = videoList.currentItem.duration - 0.01;
				if (videoTimer.getTime() > maxTime) {
					videoTimer.pause();
					videoTimer.setTime(maxTime);
					final skipUrl = videoList.currentItem.url;
					Timer.delay(() -> {
						skipVideo({
							type: SkipVideo,
							skipVideo: {
								url: skipUrl
							}
						});
					}, VIDEO_SKIP_DELAY);
					return;
				}
				final obj:WsEvent = {
					type: GetTime,
					getTime: {
						time: videoTimer.getTime().toFixed()
					}
				};
				if (videoTimer.isPaused()) obj.getTime.paused = true;
				if (isServerPause) obj.getTime.pausedByServer = true;
				if (videoTimer.getRate() != 1) {
					if (!clients.hasLeader()) videoTimer.setRate(1);
					else obj.getTime.rate = videoTimer.getRate();
				}
				send(client, obj);

			case SetTime:
				if (videoList.length == 0) return;
				if (!client.isLeader) return;
				if (Math.abs(data.setTime.time - videoTimer.getTime()) > FLASHBACK_DIST) {
					saveFlashbackTime(videoList.currentItem);
				}
				videoTimer.setTime(data.setTime.time);
				broadcastExcept(client, {
					type: data.type,
					setTime: data.setTime
				});

			case SetRate:
				if (videoList.length == 0) return;
				if (!client.isLeader) return;
				videoTimer.setRate(data.setRate.rate);
				broadcastExcept(client, {
					type: data.type,
					setRate: data.setRate
				});

			case Rewind:
				if (videoList.length == 0) return;
				if (!checkPermission(client, RewindPerm)) return;
				data.rewind.time += videoTimer.getTime();
				if (data.rewind.time < 0) data.rewind.time = 0;
				saveFlashbackTime(videoList.currentItem);
				videoTimer.setTime(data.rewind.time);
				broadcast({
					type: data.type,
					rewind: data.rewind
				});

			case Flashback:
				if (videoList.length == 0) return;
				if (!checkPermission(client, RewindPerm)) return;
				loadFlashbackTime(videoList.currentItem);
				broadcast({
					type: Rewind,
					rewind: {
						time: videoTimer.getTime()
					}
				});

			case SetLeader:
				final clientName = data.setLeader.clientName;
				if (client.name == clientName) {
					if (!checkPermission(client, RequestLeaderPerm)) return;
				} else if (!client.isLeader && clientName != "") {
					if (!checkPermission(client, SetLeaderPerm)) return;
				}
				isServerPause = false;
				clients.setLeader(clientName);
				broadcast({
					type: SetLeader,
					setLeader: {
						clientName: clientName
					}
				});
				if (videoList.length == 0) return;
				if (!clients.hasLeader()) {
					if (videoTimer.isPaused()) videoTimer.play();
					videoTimer.setRate(1);
					broadcast({
						type: Play,
						play: {
							time: videoTimer.getTime()
						}
					});
				}

			case PlayItem:
				if (!checkPermission(client, ChangeOrderPerm)) return;
				final pos = data.playItem.pos;
				if (!videoList.hasItem(pos)) return;
				if (videoTimer.getTime() > FLASHBACK_DIST) {
					saveFlashbackTime(videoList.currentItem);
				}
				videoList.setPos(pos);
				data.playItem.pos = videoList.pos;
				restartWaitTimer();
				broadcast(data);

			case SetNextItem:
				if (isPlaylistLockedFor(client)) return;
				if (!checkPermission(client, ChangeOrderPerm)) return;
				final pos = data.setNextItem.pos;
				if (!videoList.hasItem(pos)) return;
				if (pos == videoList.pos || pos == videoList.pos + 1) return;
				videoList.setNextItem(pos);
				broadcast(data);

			case ToggleItemType:
				if (isPlaylistLockedFor(client)) return;
				if (!checkPermission(client, ToggleItemTypePerm)) return;
				final pos = data.toggleItemType.pos;
				if (!videoList.hasItem(pos)) return;
				videoList.toggleItemType(pos);
				broadcast(data);

			case ClearChat:
				if (!checkPermission(client, ClearChatPerm)) return;
				messages.resize(0);
				broadcast(data);

			case ClearPlaylist:
				if (isPlaylistLockedFor(client)) return;
				if (!checkPermission(client, RemoveVideoPerm)) return;
				if (videoList.length != 0) {
					if (videoTimer.getTime() > FLASHBACK_DIST) {
						saveFlashbackTime(videoList.currentItem);
					}
				}
				videoTimer.stop();
				videoList.clear();
				broadcast(data);

			case ShufflePlaylist:
				if (videoList.length == 0) return;
				if (isPlaylistLockedFor(client)) return;
				if (!checkPermission(client, ChangeOrderPerm)) return;
				videoList.shuffle();
				broadcast({
					type: UpdatePlaylist,
					updatePlaylist: {
						videoList: videoList.getItems()
					}
				});

			case UpdatePlaylist:
				broadcast({
					type: UpdatePlaylist,
					updatePlaylist: {
						videoList: videoList.getItems()
					}
				});

			case TogglePlaylistLock:
				if (!checkPermission(client, LockPlaylistPerm)) return;
				videoList.isOpen = !videoList.isOpen;
				broadcast({
					type: TogglePlaylistLock,
					togglePlaylistLock: {
						isOpen: videoList.isOpen
					}
				});

			case Dump:
				if (!client.isAdmin) return;
				final data = {
					state: getCurrentState(),
					clients: clients.map(client -> {
						name: client.name,
						id: client.id,
						ip: clientIp(client.req),
						isBanned: client.isBanned,
						isAdmin: client.isAdmin,
						isLeader: client.isLeader,
						isUser: client.isUser,
					}),
					logs: logger.getLogs()
				}
				final json = Main.jsonStringify(data, "\t");
				serverMessage(client, "Free space: "
					+ (cache.getFreeSpace() / 1024).toFixed()
					+ "KiB");
				serverMessage(client, "Memory usage: " + js.Node.process.memoryUsage());
				send(client, {
					type: Dump,
					dump: {
						data: json
					}
				});
			case CrashTest:
				if (!client.isAdmin) return;
				trace("Crashing...");
				final arr:Array<Int> = cast null;
				arr[1]++;
			// server-to-client twitch chat events
			case TwitchMessage:
			case TwitchDeleteMessage:
			case TwitchClearUser:
			case SendTwitchMessage:
				final chat = twitchChat ?? return;
				if (client.twitchSessionId == null) {
					serverMessage(client, "Log in with Twitch to chat.");
					return;
				}
				final broadcasterId = chat.roomId;
				if (broadcasterId == null) {
					serverMessage(client, "Twitch chat is still connecting, try again.");
					return;
				}
				final text = data.sendTwitchMessage.text.trim();
				if (text.length == 0) return;
				final now = Date.now().getTime();
				if (now - client.lastTwitchMessageTime < 1000) return;
				client.lastTwitchMessageTime = now;
				main.twitchAuth.sendChatMessage(client.twitchSessionId, broadcasterId, text,
					(sent, reason) -> {
						if (sent) return;
						if (reason == "twitchSessionExpiredError") {
							serverMessage(client, "Twitch login expired, please log in again.");
						} else {
							serverMessage(client, 'Message not sent: $reason');
						}
					});
			// room password handshake happens before the client joins
			case RoomPasswordRequest:
			case RoomPassword:
		}
	}

	function clientList():Array<ClientData> {
		return [
			for (client in clients) client.getData()
		];
	}

	function sendClientList():Void {
		broadcast({
			type: UpdateClients,
			updateClients: {
				clients: clientList()
			}
		});
	}

	function sendClientListExcept(skipped:Client):Void {
		broadcastExcept(skipped, {
			type: UpdateClients,
			updateClients: {
				clients: clientList()
			}
		});
	}

	public function serverMessage(client:Client, textId:String):Void {
		send(client, {
			type: ServerMessage,
			serverMessage: {
				textId: textId
			}
		});
	}

	public function send(client:Client, data:WsEvent):Void {
		client.ws.send(Main.jsonStringify(data), null);
	}

	public function sendByName(clientName:String, data:WsEvent):Void {
		final client = clients.getByName(clientName) ?? return;
		client.ws.send(Main.jsonStringify(data), null);
	}

	public function broadcast(data:WsEvent):Void {
		final json = Main.jsonStringify(data);
		for (client in clients)
			client.ws.send(json, null);
	}

	public function broadcastExcept(skipped:Client, data:WsEvent):Void {
		final json = Main.jsonStringify(data);
		for (client in clients) {
			if (client == skipped) continue;
			client.ws.send(json, null);
		}
	}

	function skipVideo(data:WsEvent):Void {
		if (videoList.length == 0) return;
		final item = videoList.currentItem;
		if (item.url != data.skipVideo.url) return;
		final dur = videoList.currentItem.duration;
		if (videoTimer.getTime() > FLASHBACK_DIST
			&& videoTimer.getTime() < dur - FLASHBACK_DIST) {
			saveFlashbackTime(videoList.currentItem);
		}
		videoList.skipItem();
		if (videoList.length > 0) restartWaitTimer();
		broadcast(data);
	}

	function checkPermission(client:Client, perm:Permission):Bool {
		if (client.isBanned) checkBan(client);
		final state = client.hasPermission(perm, config.permissions);
		if (!state) {
			serverMessage(client, 'accessError|$perm');
		}
		return state;
	}

	function checkBan(client:Client):Void {
		if (client.isAdmin) {
			client.isBanned = false;
			return;
		}
		final ip = clientIp(client.req);
		final currentTime = Date.now().getTime();
		for (ban in userList.bans.reversed()) {
			if (ban.ip != ip) continue;
			final isOutdated = ban.toDate.getTime() < currentTime;
			client.isBanned = !isOutdated;
			if (isOutdated) {
				userList.bans.remove(ban);
				trace('${client.name} ban removed');
				sendClientList();
			}
			break;
		}
	}

	final matchHtmlChars = ~/[&^<>'"]/;
	final matchGuestName = ~/guest [0-9]+/;

	public function isBadClientName(name:String):Bool {
		if (name.length > config.maxLoginLength) return true;
		if (name.length == 0) return true;
		if (matchHtmlChars.match(name)) return true;
		if (matchGuestName.match(name)) return true;
		if (clients.exists(i -> i.name.toLowerCase() == name)) return true;
		return false;
	}

	var waitVideoStart:Null<Timer>;
	var loadedClientsCount = 0;

	function restartWaitTimer():Void {
		videoTimer.stop();
		waitVideoStart?.stop();
		waitVideoStart = Timer.delay(startVideoPlayback, VIDEO_START_MAX_DELAY);
	}

	function prepareVideoPlayback():Void {
		if (videoTimer.isStarted) return;
		loadedClientsCount++;
		if (loadedClientsCount == 1) restartWaitTimer();
		if (loadedClientsCount >= clients.length) startVideoPlayback();
	}

	function startVideoPlayback():Void {
		waitVideoStart?.stop();
		loadedClientsCount = 0;
		broadcast({type: VideoLoaded});
		isServerPause = false;
		videoTimer.start();
	}

	function saveFlashbackTime(item:VideoItem):Void {
		final url = item.url;
		final duration = item.duration;
		final time = videoTimer.getTime();
		final flashbackTime = findFlashbackTime(url, duration);
		if (Math.abs(flashbackTime - time) < FLASHBACK_DIST) return;
		addRecentFlashback(url, duration, time);
	}

	function loadFlashbackTime(item:VideoItem):Void {
		final url = item.url;
		final duration = item.duration;
		final time = videoTimer.getTime();
		final flashbackTime = findFlashbackTime(url, duration);
		videoTimer.setTime(flashbackTime);
		addRecentFlashback(url, duration, time);
	}

	function findFlashbackTime(url:String, duration:Float):Float {
		return findFlashbackItem(url, duration)?.time ?? 0.0;
	}

	function findFlashbackItem(url:String, ?duration:Float):Null<FlashbackItem> {
		var item = flashbacks.find(item -> item.url == url);
		// if there is no url match, find recent flashback item with same duration
		if (duration != null && item == null) {
			item = flashbacks.find(item -> item.duration == duration);
		}
		return item;
	}

	function addRecentFlashback(url:String, duration:Float, time:Float):Void {
		flashbacks.remove(findFlashbackItem(url));
		flashbacks.unshift({
			url: url,
			duration: duration,
			time: time
		});
		while (flashbacks.length > FLASHBACKS_COUNT) {
			flashbacks.pop();
		}
	}

	function isPlaylistLockedFor(client:Client):Bool {
		if (!videoList.isOpen) {
			if (!checkPermission(client, LockPlaylistPerm)) return true;
		}
		return false;
	}

	public function hasPlaylistUrl(url:String):Bool {
		return videoList.exists(item -> item.url == url);
	}
}

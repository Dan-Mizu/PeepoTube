package server;

import Types.Permission;
import Types.PlayerType;
import Types.ServerConfig;
import Types.UserList;
import Types.WsEvent;
import haxe.Json;
import haxe.Timer;
import haxe.crypto.Sha256;
import js.Node.__dirname;
import js.Node.process;
import js.node.Http;
import js.node.Https;
import js.node.http.IncomingMessage;
import js.node.url.URL;
import js.npm.ws.Server as WSServer;
import js.npm.ws.WebSocket;
import server.cache.Cache;
import sys.FileSystem;
import sys.io.File;

private typedef MainOptions = {
	loadState:Bool,
	/** Field-by-field config override, used by tests **/
	?customConfig:Dynamic,
}

class Main {
	public static inline var MIN_PASSWORD_LENGTH = 4;
	public static inline var MAX_PASSWORD_LENGTH = 50;
	static inline var SERVER_VERSION = 2;

	final rootDir = '$__dirname/..';

	public final userDir:String;
	public final roomsDir:String;
	public final logsDir:String;
	public final config:ServerConfig;
	public final isNoState:Bool;
	public final verbose:Bool;
	public final userList:UserList;
	public final cache:Cache;
	public final rooms:RoomManager;
	public final twitchAuth:server.twitch.TwitchAuth;
	public final playersCacheSupport:Array<PlayerType> = [RawType];

	public var globalIp(default, null):String;
	public var port(default, null):Int;

	public final localIp:String;

	var wss:WSServer;
	final consoleInput:ConsoleInput;
	final cacheDir:String;

	/** All clients across all rooms **/
	public var clients(get, never):Array<Client>;

	function get_clients():Array<Client> {
		final all:Array<Client> = [];
		for (room in rooms.rooms) {
			for (client in room.clients) all.push(client);
		}
		return all;
	}

	static function main():Void {
		new Main({
			loadState: true
		});
	}

	final customConfigOverride:Null<Dynamic>;

	function new(opts:MainOptions) {
		isNoState = !opts.loadState;
		customConfigOverride = opts.customConfig;
		final args = Utils.parseArgs(Sys.args(), false);
		verbose = args.exists("verbose");
		userDir = '$rootDir/user';
		roomsDir = '$userDir/rooms';
		cacheDir = '$userDir/res/cache';

		// process.on("exit", exit);
		process.on("SIGINT", exit); // ctrl+c
		process.on("SIGUSR1", exit); // kill pid
		process.on("SIGUSR2", exit);
		process.on("SIGTERM", exit);
		process.on("uncaughtException", err -> {
			logError("uncaughtException", {
				message: err.message,
				stack: err.stack
			});
			exit();
		});
		process.on("unhandledRejection", (err, promise) -> {
			if (err is js.lib.Error) {
				final err:js.lib.Error = err;
				logError("unhandledRejection", {
					message: err.message,
					stack: err.stack
				});
			} else {
				logError("unhandledRejection", '$err');
			}
			exit();
		});

		config = loadUserConfig();
		config.serverVersion = SERVER_VERSION;
		config.isVerbose = verbose;
		userList = loadUsers();
		config.salt = generateConfigSalt(userList);

		final env:Dynamic = process.env;
		// first non-empty wins: compose interpolation can set env vars to ""
		// (e.g. `TWITCH_CLIENT_ID: '${TWITCH_CLIENT_ID}'` with no value),
		// which must not shadow creds from user/config.json
		inline function firstNonEmpty(envValue:Null<String>, configValue:Null<String>):Null<String> {
			if (envValue != null && envValue.length > 0) return envValue;
			return configValue;
		}
		server.twitch.TwitchApi.init(
			firstNonEmpty(env.TWITCH_CLIENT_ID, config.twitchClientId),
			firstNonEmpty(env.TWITCH_CLIENT_SECRET, config.twitchClientSecret)
		);
		twitchAuth = new server.twitch.TwitchAuth(this);

		consoleInput = new ConsoleInput(this);
		consoleInput.initConsoleInput();
		cache = new Cache(this, cacheDir);
		if (cache.isYtReady) playersCacheSupport.push(YoutubeType);
		initIntergationHandlers();
		rooms = new RoomManager(this);
		rooms.init();
		logsDir = '${rooms.defaultRoom.roomDir}/logs';
		cache.setStorageLimit(cast config.cacheStorageLimitGiB * 1024 * 1024 * 1024);

		if (config.localNetworkOnly) localIp = "127.0.0.1";
		else localIp = Utils.getLocalIp();
		globalIp = localIp;
		port = config.port;
		final envPort = (process.env : Dynamic).PORT;
		if (envPort != null) port = envPort;
		final argPort = args["port"];
		if (argPort != null) {
			final newPort = Std.parseInt(argPort);
			if (newPort != null) port = newPort;
		}

		var attempts = isNoState ? 500 : 5;
		function preparePort():Void {
			Utils.isPortFree(port, isFree -> {
				if (!isFree && attempts > 0) {
					trace('Warning: port $port is already in use. Changed to ${port + 1}');
					attempts--;
					port++;
					preparePort();
					return;
				}
				runServer();
			});
		}
		preparePort();
	}

	function isDefaultPort():Bool {
		return port == 80 || port == 443;
	}

	function getPort(protocol:String):Int {
		if (!isDefaultPort()) return port;
		return switch protocol {
			case "https": 443;
			case "http", _: 80;
		}
	}

	function runServer():Void {
		final ssl = getSslConfig(config);
		final protocol = ssl == null ? "http" : "https";
		final port = getPort(protocol);
		final colonPort = isDefaultPort() ? "" : ':$port';

		trace('Local: $protocol://$localIp$colonPort');
		if (config.localNetworkOnly) {
			trace("Global network is disabled in config");
		} else {
			if (!isNoState) Utils.getGlobalIp(ip -> {
				final isIp6 = ip.contains(":");
				if (isIp6) ip = '[$ip]';
				globalIp = ip;
				trace('Global: $protocol://$globalIp$colonPort');
			});
		}

		final dir = '$rootDir/res';
		final httpServer = new HttpServer(this, {
			dir: dir,
			customDir: '$userDir/res',
			allowLocalRequests: config.localAdmins,
			cache: cache,
		});
		Lang.init('$dir/langs');

		final server = if (ssl == null) {
			Http.createServer(httpServer.serveFiles);
		} else {
			if (isDefaultPort()) {
				try {
					final redirectHttpServer = Http.createServer((req, res) -> {
						final host = req.headers["host"] ?? "";
						final location = 'https://$host${req.url}';
						res.writeHead(302, {"location": location});
						res.end();
					});
					redirectHttpServer.listen(80);
				} catch (e) {
					trace("Cannot run http server on port 80 for https redirects:", e);
				}
			}

			Https.createServer({key: ssl.key, cert: ssl.cert}, httpServer.serveFiles);
		}
		wss = new WSServer({server: cast server});
		wss.on("connection", onConnect);
		if (config.localNetworkOnly) server.listen(port, localIp, onServerInited);
		else server.listen(port, onServerInited);

		new Timer(25000).run = () -> {
			for (client in clients) {
				if (client.isAlive) {
					client.isAlive = false;
					client.ws.ping();
					continue;
				}
				client.ws.terminate();
			}
		};
	}

	function getSslConfig(config:ServerConfig):Null<{key:String, cert:String}> {
		final c = config;
		if (c.sslKeyPemPath.length == 0 && c.sslCertPemPath.length == 0) return null;
		final hasBoth = FileSystem.exists(c.sslKeyPemPath)
			&& FileSystem.exists(c.sslCertPemPath);
		if (hasBoth) {
			final key = File.getContent(c.sslKeyPemPath);
			final cert = File.getContent(c.sslCertPemPath);
			return {
				key: key,
				cert: cert
			}
		}

		if (!FileSystem.exists(c.sslKeyPemPath))
			trace('sslKeyPemPath: absolute file path not found: ${c.sslKeyPemPath}');
		if (!FileSystem.exists(c.sslCertPemPath))
			trace('sslCertPemPath: absolute file path not found: ${c.sslCertPemPath}');
		return null;
	}

	dynamic function onServerInited():Void {};

	public function exit():Void {
		// tolerant of an early-startup crash: fields below may not have
		// been reached in the constructor yet, or the disk write itself
		// may be what's broken (e.g. an unwritable mounted data dir) -
		// exit() must still reach process.exit() with a clean diagnostic
		try {
			rooms?.saveAll();
		} catch (e) {
			trace('exit: failed to save room state: $e');
		}
		try {
			if (userList != null) writeUsers(userList);
		} catch (e) {
			trace('exit: failed to save users: $e');
		}
		process.exit();
	}

	function generateConfigSalt(users:UserList):String {
		users.salt ??= Sha256.encode('${Math.random()}');
		return users.salt;
	}

	function loadUserConfig():ServerConfig {
		final config = getUserConfig();
		inline function getPermissions(type:Permission):Array<Permission> {
			return Reflect.field(config.permissions, cast type);
		}
		final groups = [GuestPerm, UserPerm, LeaderPerm, AdminPerm];
		for (field in groups) {
			final group = getPermissions(field);
			for (type in groups) {
				if (type == field) continue;
				if (group.indexOf(type) == -1) continue;
				group.remove(type);
				for (item in getPermissions(type)) {
					group.push(item);
				}
			}
		}
		return config;
	}

	function getUserConfig():ServerConfig {
		final config:ServerConfig = Json.parse(File.getContent('$rootDir/default-config.json'));
		if (customConfigOverride != null) {
			for (field in Reflect.fields(customConfigOverride)) {
				Reflect.setField(config, field, Reflect.field(customConfigOverride, field));
			}
		}
		if (isNoState) return config;
		final customPath = '$userDir/config.json';
		if (!FileSystem.exists(customPath)) return config;
		final customConfig:ServerConfig = Json.parse(File.getContent(customPath));
		for (field in Reflect.fields(customConfig)) {
			if (Reflect.field(config, field) == null) {
				trace('Warning: config field "$field" is unknown');
			}
			Reflect.setField(config, field, Reflect.field(customConfig, field));
		}
		final emoteCopies:Map<String, Bool> = [];
		for (emote in config.emotes) {
			if (emoteCopies[emote.name]) trace('Warning: emote name "${emote.name}" has copy');
			emoteCopies[emote.name] = true;
			if (!verbose) continue;
			if (emoteCopies[emote.image]) {
				trace('Warning: emote url of name "${emote.name}" has copy');
			}
			emoteCopies[emote.image] = true;
		}
		return config;
	}

	function loadUsers():UserList {
		final customPath = '$userDir/users.json';
		if (isNoState || !FileSystem.exists(customPath)) return {
			admins: [],
			bans: []
		};
		final users:UserList = Json.parse(File.getContent(customPath));
		users.admins ??= [];
		users.bans ??= [];
		for (field in users.bans) {
			field.toDate = Date.fromString(cast field.toDate);
		}
		return users;
	}

	function writeUsers(users:UserList):Void {
		Utils.ensureDir(userDir);
		final data:UserList = {
			admins: users.admins,
			bans: [
				for (field in users.bans) {
					ip: field.ip,
					toDate: cast field.toDate.toString()
				}
			],
			salt: users.salt
		}
		File.saveContent('$userDir/users.json', Json.stringify(data, "\t"));
	}

	function logError(type:String, data:Dynamic):Void {
		// print first and unconditionally: if this is an early-startup crash
		// (cache/userDir not writable yet), everything below can itself
		// throw, and the original error must not get lost behind that
		trace(type, data);
		try {
			cache?.removeOlderCache(1024 * 1024);
			final crashesFolder = '$userDir/crashes';
			Utils.ensureDir(crashesFolder);
			final name = DateTools.format(Date.now(), "%Y-%m-%d_%H_%M_%S") + "-" + type;
			File.saveContent('$crashesFolder/$name.json', Json.stringify(data, "\t"));
		} catch (e) {
			trace('logError: failed to persist crash log: $e');
		}
	}

	function initIntergationHandlers():Void {
		// Prevent heroku-like services to sleep when clients online
		var url = process.env["APP_URL"] ?? return;
		if (!url.startsWith("http")) url = 'http://$url';
		new Timer(10 * 60 * 1000).run = () -> {
			if (clients.length == 0) return;
			trace('Ping $url');
			Http.get(url, r -> {});
		}
	}

	public function clientIp(req:IncomingMessage):String {
		if (config.allowProxyIps) {
			final forwarded:String = req.headers["x-forwarded-for"];
			if (forwarded == null || forwarded.length == 0) return req.socket.remoteAddress;
			return forwarded.split(",")[0].trim();
		}
		return req.socket.remoteAddress;
	}

	public function addAdmin(name:String, password:String):Void {
		password += config.salt;
		final hash = Sha256.encode(password);
		userList.admins.push({
			name: name,
			hash: hash
		});
		trace('Admin $name added.');
	}

	public function removeAdmin(name:String):Void {
		userList.admins.remove(
			userList.admins.find(item -> item.name == name)
		);
		trace('Admin $name removed.');
	}

	public function hasAdmins():Bool {
		return userList.admins.length > 0;
	}

	public function replayLog(events:Array<ServerEvent>):Void {
		rooms.defaultRoom.replayLog(events);
	}

	function onConnect(ws:WebSocket, req:IncomingMessage):Void {
		final slug = getUrlSlug(req.url);
		if (slug == null) {
			rooms.defaultRoom.onConnect(ws, req);
			return;
		}
		final room = rooms.resolve(slug);
		if (room != null) {
			room.onConnect(ws, req);
			return;
		}
		// unknown slug: it might be a twitch channel name
		rooms.resolveTwitchChannelRoom(slug, room -> {
			if (room == null) {
				(ws : Dynamic).close(1008, "Unknown room");
				return;
			}
			room.onConnect(ws, req);
		});
	}

	/** Room slug from a request url, `null` for the root path. **/
	function getUrlSlug(link:String):Null<String> {
		var pathname = try {
			if (link.startsWith("/")) link = 'http://127.0.0.1$link';
			new URL(link).pathname;
		} catch (e) {
			"/";
		}
		if (pathname.length > 1 && pathname.endsWith("/")) {
			pathname = pathname.substr(0, pathname.length - 1);
		}
		if (pathname == "/") return null;
		return pathname.substr(1).toLowerCase();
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
		client.ws.send(jsonStringify(data), null);
	}

	public function sendByName(clientName:String, data:WsEvent):Void {
		final client = clients.getByName(clientName) ?? return;
		client.ws.send(jsonStringify(data), null);
	}

	public static function jsonStringify(data:Any, ?space:String):String {
		return Json.stringify(data, jsonFilterNulls, space);
	}

	static function jsonFilterNulls(key:Any, value:Any):Any {
		#if js
		if (value == null) return js.Lib.undefined;
		#end
		return value;
	}

	public function isBadClientName(name:String):Bool {
		for (room in rooms.rooms) {
			if (room.isBadClientName(name)) return true;
		}
		return false;
	}

	public function hasPlaylistUrl(url:String):Bool {
		for (room in rooms.rooms) {
			if (room.hasPlaylistUrl(url)) return true;
		}
		return false;
	}
}

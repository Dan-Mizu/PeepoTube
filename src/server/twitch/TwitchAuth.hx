package server.twitch;

import haxe.Json;
import js.lib.Promise;
import js.node.Crypto;
import js.node.http.IncomingMessage;
import js.node.http.ServerResponse;
import js.node.url.URL;
import sys.FileSystem;
import sys.io.File;

using tools.HttpServerTools;

typedef TwitchSession = {
	var accessToken:String;
	var refreshToken:String;
	var userId:String;
	var login:String;
	var displayName:String;
	var color:String;
	var ?avatar:String;
}

private typedef SessionStore = {
	sessions:Dynamic // sessionId -> TwitchSession
}

/**
	Twitch OAuth (authorization code flow). Tokens never leave the server:
	sessions are keyed by a random id stored in an HttpOnly cookie.
**/
class TwitchAuth {
	static inline var COOKIE_NAME = "synctube_twitch";
	static inline var COOKIE_MAX_AGE = 30 * 24 * 60 * 60;
	static inline var STATE_TTL = 10 * 60 * 1000;
	static inline var SCOPES = "user:write:chat";

	final main:Main;
	final sessions:Map<String, TwitchSession> = [];
	final pendingStates:Map<String, {room:String, time:Float}> = [];
	final sessionsPath:String;

	public function new(main:Main) {
		this.main = main;
		sessionsPath = '${main.userDir}/twitch-sessions.json';
		loadSessions();
	}

	function loadSessions():Void {
		if (main.isNoState) return;
		if (!FileSystem.exists(sessionsPath)) return;
		try {
			final store:SessionStore = Json.parse(File.getContent(sessionsPath));
			for (id in Reflect.fields(store.sessions)) {
				sessions[id] = Reflect.field(store.sessions, id);
			}
		} catch (e) {
			trace('Failed to load twitch sessions: $e');
		}
	}

	function saveSessions():Void {
		if (main.isNoState) return;
		final store:SessionStore = {sessions: {}};
		for (id => session in sessions) {
			Reflect.setField(store.sessions, id, session);
		}
		Utils.ensureDir(main.userDir);
		File.saveContent(sessionsPath, Json.stringify(store, "\t"));
	}

	function baseUrl():String {
		final env:Dynamic = js.Node.process.env;
		final url:Null<String> = env.BASE_URL ?? main.config.baseUrl;
		if (url != null && url.length > 0) {
			return url.endsWith("/") ? url.substr(0, url.length - 1) : url;
		}
		return 'http://localhost:${main.port}';
	}

	function redirectUri():String {
		return '${baseUrl()}/auth/twitch/callback';
	}

	function isSecure():Bool {
		return baseUrl().startsWith("https:");
	}

	/** Handles `/auth/twitch/*` requests. **/
	public function handleRequest(req:IncomingMessage, res:ServerResponse, url:URL):Void {
		switch url.pathname {
			case "/auth/twitch/login":
				onLogin(req, res, url);
			case "/auth/twitch/callback":
				onCallback(req, res, url);
			case "/auth/twitch/logout":
				onLogout(req, res);
			case _:
				res.statusCode = 404;
				res.end("Not found");
		}
	}

	function onLogin(req:IncomingMessage, res:ServerResponse, url:URL):Void {
		if (!TwitchApi.isConfigured) {
			res.statusCode = 503;
			res.end("Twitch login is not configured on this server.");
			return;
		}
		final room = url.searchParams.get("room") ?? "";
		final state = randomToken();
		pendingStates[state] = {room: room, time: Date.now().getTime()};
		cleanupStates();
		final authUrl = "https://id.twitch.tv/oauth2/authorize"
			+ '?client_id=${TwitchApi.clientId}'
			+ '&redirect_uri=${encode(redirectUri())}'
			+ "&response_type=code"
			+ '&scope=${encode(SCOPES)}'
			+ '&state=$state';
		res.redirect(authUrl);
	}

	function onCallback(req:IncomingMessage, res:ServerResponse, url:URL):Void {
		final state = url.searchParams.get("state") ?? "";
		final pending = pendingStates[state];
		if (pending == null) {
			res.statusCode = 400;
			res.end("Invalid or expired state, please try logging in again.");
			return;
		}
		pendingStates.remove(state);
		final room = pending.room.length > 0 ? pending.room : main.rooms.defaultRoom.slug;
		final code = url.searchParams.get("code");
		if (code == null) {
			// user denied access
			res.redirect('/$room');
			return;
		}
		exchangeCode(code).then(session -> {
			final sessionId = randomToken();
			sessions[sessionId] = session;
			saveSessions();
			final secure = isSecure() ? " Secure;" : "";
			res.setHeader("set-cookie",
				'$COOKIE_NAME=$sessionId; Max-Age=$COOKIE_MAX_AGE; Path=/; HttpOnly;$secure SameSite=Lax');
			res.redirect('/$room');
			trace('Twitch login: ${session.displayName} (${session.login})');
		}).catchError(err -> {
			trace('Twitch login failed: $err');
			res.statusCode = 502;
			res.end("Twitch login failed, please try again.");
		});
	}

	function onLogout(req:IncomingMessage, res:ServerResponse):Void {
		final found = getSessionFromReq(req);
		if (found != null) {
			sessions.remove(found.id);
			saveSessions();
		}
		final secure = isSecure() ? " Secure;" : "";
		res.setHeader("set-cookie",
			'$COOKIE_NAME=; Max-Age=0; Path=/; HttpOnly;$secure SameSite=Lax');
		final referer:Null<String> = req.headers["referer"];
		res.redirect(referer ?? "/");
	}

	function exchangeCode(code:String):Promise<TwitchSession> {
		return tokenRequest("grant_type=authorization_code"
			+ '&code=${encode(code)}'
			+ '&redirect_uri=${encode(redirectUri())}'
		).then(tokens -> {
			final accessToken:String = tokens.access_token;
			final refreshToken:String = tokens.refresh_token;
			return fetchUser(accessToken).then(user -> {
				final session:TwitchSession = {
					accessToken: accessToken,
					refreshToken: refreshToken,
					userId: user.id,
					login: user.login,
					displayName: user.displayName,
					color: "",
					avatar: user.avatar,
				};
				return fetchColor(accessToken, user.id).then(color -> {
					session.color = color;
					return session;
				});
			});
		});
	}

	function tokenRequest(bodyParams:String):Promise<Dynamic> {
		final body = 'client_id=${TwitchApi.clientId}'
			+ '&client_secret=${TwitchApi.clientSecret}'
			+ '&$bodyParams';
		return TwitchApi.fetchJson("https://id.twitch.tv/oauth2/token", {
			method: "POST",
			headers: {"Content-Type": "application/x-www-form-urlencoded"},
			body: body,
		});
	}

	function fetchUser(accessToken:String):Promise<{id:String, login:String, displayName:String, avatar:String}> {
		return userApi(accessToken, "GET", "users", null).then(result -> {
			if (result.status != 200) throw 'HTTP ${result.status} for helix/users';
			final user:Dynamic = (result.data.data : Array<Dynamic>)[0];
			return {
				id: (user.id : String),
				login: (user.login : String),
				displayName: (user.display_name : String),
				avatar: (user.profile_image_url : String) ?? "",
			};
		});
	}

	function fetchColor(accessToken:String, userId:String):Promise<String> {
		return userApi(accessToken, "GET", 'chat/color?user_id=$userId', null).then(result -> {
			final entry:Dynamic = (result.data.data : Array<Dynamic>)[0] ?? {};
			return (entry.color : String) ?? "";
		}).catchError(_ -> "");
	}

	/** Helix request with a user token; resolves to `{status, data}`. **/
	function userApi(accessToken:String, method:String, path:String, body:Null<Dynamic>):Promise<{status:Int, data:Dynamic}> {
		final opts:Dynamic = {
			method: method,
			headers: {
				"Client-ID": TwitchApi.clientId,
				"Authorization": 'Bearer $accessToken',
				"Content-Type": "application/json",
			},
		};
		if (body != null) opts.body = Json.stringify(body);
		return js.Syntax.code(
			"fetch({0}, {1}).then(r => r.json().catch(() => null).then(j => ({status: r.status, data: j})))",
			'https://api.twitch.tv/helix/$path', opts
		);
	}

	function refreshSession(sessionId:String):Promise<Bool> {
		final session = sessions[sessionId];
		if (session == null) return Promise.resolve(false);
		return tokenRequest("grant_type=refresh_token"
			+ '&refresh_token=${encode(session.refreshToken)}'
		).then(tokens -> {
			session.accessToken = tokens.access_token;
			if (tokens.refresh_token != null) session.refreshToken = tokens.refresh_token;
			saveSessions();
			return true;
		}).catchError(err -> {
			trace('Twitch token refresh failed for ${session.login}: $err');
			return false;
		});
	}

	public function getSession(sessionId:String):Null<TwitchSession> {
		return sessions[sessionId];
	}

	public function getSessionFromReq(req:IncomingMessage):Null<{id:String, session:TwitchSession}> {
		final cookies:Null<String> = req.headers["cookie"];
		if (cookies == null) return null;
		for (part in cookies.split(";")) {
			final pair = part.trim();
			if (!pair.startsWith('$COOKIE_NAME=')) continue;
			final id = pair.substr(COOKIE_NAME.length + 1);
			final session = sessions[id] ?? return null;
			return {id: id, session: session};
		}
		return null;
	}

	/**
		Posts a message to the channel's real Twitch chat as the session user.
		Retries once with a refreshed token on 401.
	**/
	public function sendChatMessage(sessionId:String, broadcasterId:String, text:String,
			callback:(sent:Bool, reason:String) -> Void):Void {
		final session = sessions[sessionId];
		if (session == null) {
			callback(false, "twitchSessionExpiredError");
			return;
		}
		function attempt(isRetry:Bool):Void {
			userApi(session.accessToken, "POST", "chat/messages", {
				broadcaster_id: broadcasterId,
				sender_id: session.userId,
				message: text,
			}).then(result -> {
				if (result.status == 401 && !isRetry) {
					refreshSession(sessionId).then(ok -> {
						if (ok) attempt(true);
						else callback(false, "twitchSessionExpiredError");
					});
					return;
				}
				if (result.status != 200) {
					final message:Null<String> = result.data?.message;
					callback(false, message ?? 'HTTP ${result.status}');
					return;
				}
				final entry:Dynamic = (result.data.data : Array<Dynamic>)[0] ?? {};
				if (entry.is_sent == true) {
					callback(true, "");
				} else {
					final reason:Null<String> = entry.drop_reason?.message;
					callback(false, reason ?? "message was dropped");
				}
			}).catchError(err -> {
				callback(false, '$err');
			});
		}
		attempt(false);
	}

	function cleanupStates():Void {
		final now = Date.now().getTime();
		for (state => pending in pendingStates) {
			if (now - pending.time > STATE_TTL) pendingStates.remove(state);
		}
	}

	function randomToken():String {
		return (Crypto : Dynamic).randomBytes(24).toString("hex");
	}

	inline function encode(data:String):String {
		return js.Syntax.code("encodeURIComponent({0})", data);
	}
}

package server.twitch;

import Types.TwitchBadge;
import js.lib.Promise;

/**
	Twitch Helix API client using an app access token (client-credentials flow).
	Optional: without credentials the chat mirror still works, only Twitch
	badges are missing.
**/
class TwitchApi {
	@:allow(server.twitch)
	static var clientId:Null<String>;
	@:allow(server.twitch)
	static var clientSecret:Null<String>;
	static var appToken:Null<String>;
	static var tokenExpiry = 0.0;

	public static var isConfigured(get, never):Bool;

	static function get_isConfigured():Bool {
		return clientId != null && clientSecret != null;
	}

	public static function init(id:Null<String>, secret:Null<String>):Void {
		if (id != null && id.length > 0) clientId = id;
		if (secret != null && secret.length > 0) clientSecret = secret;
		if (!isConfigured) {
			trace("Note: TWITCH_CLIENT_ID / TWITCH_CLIENT_SECRET are not set, Twitch badges and login are disabled");
		}
	}

	public static function fetchJson(url:String, ?opts:Dynamic):Promise<Dynamic> {
		return js.Syntax.code(
			"fetch({0}, {1}).then(r => { if (!r.ok) throw new Error('HTTP ' + r.status + ' for ' + {0}); return r.json(); })",
			url, opts
		);
	}

	static function getAppToken():Promise<String> {
		if (appToken != null && Date.now().getTime() < tokenExpiry - 60 * 1000) {
			return Promise.resolve(appToken);
		}
		final url = "https://id.twitch.tv/oauth2/token"
			+ '?client_id=$clientId&client_secret=$clientSecret'
			+ "&grant_type=client_credentials";
		return fetchJson(url, {method: "POST"}).then(data -> {
			appToken = data.access_token;
			tokenExpiry = Date.now().getTime() + data.expires_in * 1000;
			return appToken;
		});
	}

	public static function helix(path:String, ?opts:Dynamic):Promise<Dynamic> {
		if (!isConfigured) return Promise.reject("Twitch API is not configured");
		return getAppToken().then(token -> {
			final headers:Dynamic = {
				"Client-ID": clientId,
				"Authorization": 'Bearer $token',
			};
			final requestOpts:Dynamic = opts ?? {};
			requestOpts.headers ??= headers;
			return fetchJson('https://api.twitch.tv/helix/$path', requestOpts);
		});
	}

	/** Resolves a Twitch login name to its user, `null` if it doesn't exist. **/
	public static function getUserByLogin(login:String):Promise<Null<{
		id:String,
		login:String,
		displayName:String
	}>> {
		if (!isConfigured) return Promise.resolve(null);
		return helix('users?login=$login').then(data -> {
			final user:Dynamic = (data.data : Array<Dynamic>)[0];
			if (user == null) return null;
			return {
				id: (user.id : String),
				login: (user.login : String),
				displayName: (user.display_name : String),
			};
		}).catchError(err -> {
			trace('Twitch user lookup failed for "$login": $err');
			return null;
		});
	}

	static final matchDurationPart = ~/(\d+)([hms])/g;

	/** Parses helix duration strings like "1h2m3s" into seconds. **/
	public static function parseDuration(duration:String):Float {
		var total = 0.0;
		matchDurationPart.map(duration, ereg -> {
			final value = Std.parseInt(ereg.matched(1)) ?? 0;
			total += switch ereg.matched(2) {
				case "h": value * 3600;
				case "m": value * 60;
				case _: value;
			}
			return "";
		});
		return total;
	}

	/** Title + duration of a VOD, `null` when it doesn't exist. **/
	public static function getVodInfo(id:String):Promise<Null<{title:String, duration:Float}>> {
		if (!isConfigured) return Promise.resolve(null);
		return helix('videos?id=$id').then(data -> {
			final video:Dynamic = (data.data : Array<Dynamic>)[0];
			if (video == null) return null;
			return {
				title: (video.title : String),
				duration: parseDuration(video.duration),
			};
		}).catchError(err -> {
			trace('Twitch vod lookup failed for "$id": $err');
			return null;
		});
	}

	/** Title + duration of a clip, `null` when it doesn't exist. **/
	public static function getClipInfo(id:String):Promise<Null<{title:String, duration:Float}>> {
		if (!isConfigured) return Promise.resolve(null);
		return helix('clips?id=$id').then(data -> {
			final clip:Dynamic = (data.data : Array<Dynamic>)[0];
			if (clip == null) return null;
			return {
				title: (clip.title : String),
				duration: (clip.duration : Float),
			};
		}).catchError(err -> {
			trace('Twitch clip lookup failed for "$id": $err');
			return null;
		});
	}

	/** Current stream title of a live channel, `null` when offline/unknown. **/
	public static function getStreamInfo(login:String):Promise<Null<{title:String, duration:Float}>> {
		if (!isConfigured) return Promise.resolve(null);
		return helix('streams?user_login=$login').then(data -> {
			final stream:Dynamic = (data.data : Array<Dynamic>)[0];
			if (stream == null) return null;
			return {
				title: (stream.title : String),
				duration: 0.0,
			};
		}).catchError(err -> {
			trace('Twitch stream lookup failed for "$login": $err');
			return null;
		});
	}

	/** Global + channel chat badges as a `"setId/version" => badge` map. **/
	public static function getBadges(roomId:String):Promise<Map<String, TwitchBadge>> {
		final map = new Map<String, TwitchBadge>();
		if (!isConfigured) return Promise.resolve(map);
		final requests = [
			helix("chat/badges/global"),
			helix('chat/badges?broadcaster_id=$roomId'),
		].map(p -> p.catchError(err -> {
			trace('Twitch badges request failed: $err');
			return null;
		}));
		return Promise.all(requests).then(results -> {
			for (result in (results : Array<Dynamic>)) {
				if (result == null) continue;
				final sets:Array<Dynamic> = result.data ?? [];
				for (set in sets) {
					final versions:Array<Dynamic> = set.versions ?? [];
					for (v in versions) {
						map['${set.set_id}/${v.id}'] = {
							title: v.title,
							url: v.image_url_2x ?? v.image_url_1x,
						};
					}
				}
			}
			return map;
		});
	}
}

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

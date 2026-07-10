package server.twitch;

import js.lib.Promise;
import server.twitch.TwitchApi.fetchJson;

typedef ChatEmote = {
	name:String,
	url:String,
	/** "7tv", "bttv" or "ffz" **/
	provider:String,
	isZeroWidth:Bool
}

/**
	Fetches third-party emotes (7TV, BTTV, FFZ) from their public APIs.
	Every provider failure degrades to an empty list.
**/
class EmoteProvider {
	static inline var GLOBAL_TTL = 6 * 60 * 60 * 1000;

	/** BTTV has no zero-width flag in its API; these are the known overlay emotes **/
	static final bttvZeroWidth = [
		"SoSnowy", "IceCold", "SantaHat", "TopHat",
		"ReinDeer", "CandyCane", "cvMask", "cvHazmat",
	];

	static var globalCache:Null<Promise<Array<ChatEmote>>>;
	static var globalCacheTime = 0.0;

	/** Merged global emotes of all providers, cached for `GLOBAL_TTL`. **/
	public static function getGlobalEmotes():Promise<Array<ChatEmote>> {
		final now = Date.now().getTime();
		if (globalCache != null && now - globalCacheTime < GLOBAL_TTL) {
			return globalCache;
		}
		globalCacheTime = now;
		globalCache = merge([
			sevenTvGlobal(),
			bttvGlobal(),
			ffzGlobal(),
		]);
		return globalCache;
	}

	/** Merged channel emotes of all providers, no caching (callers cache per room). **/
	public static function getChannelEmotes(roomId:String):Promise<Array<ChatEmote>> {
		return merge([
			sevenTvChannel(roomId),
			bttvChannel(roomId),
			ffzChannel(roomId),
		]);
	}

	static function merge(requests:Array<Promise<Array<ChatEmote>>>):Promise<Array<ChatEmote>> {
		return Promise.all(requests.map(p -> p.catchError(err -> {
			trace('Emote provider request failed: $err');
			return [];
		}))).then(results -> {
			final all:Array<ChatEmote> = [];
			for (list in (results : Array<Array<ChatEmote>>)) {
				for (emote in list) all.push(emote);
			}
			return all;
		});
	}

	static function sevenTvEmotes(emotes:Null<Array<Dynamic>>):Array<ChatEmote> {
		final result:Array<ChatEmote> = [];
		if (emotes == null) return result;
		for (emote in emotes) {
			final entryFlags:Int = emote.flags ?? 0;
			final data:Dynamic = emote.data ?? {};
			final dataFlags:Int = data.flags ?? 0;
			result.push({
				name: (emote.name : String),
				url: 'https://cdn.7tv.app/emote/${emote.id}/2x.webp',
				provider: "7tv",
				isZeroWidth: entryFlags & 1 != 0 || dataFlags & 256 != 0,
			});
		}
		return result;
	}

	static function sevenTvGlobal():Promise<Array<ChatEmote>> {
		return fetchJson("https://7tv.io/v3/emote-sets/global")
			.then(data -> sevenTvEmotes(data.emotes));
	}

	static function sevenTvChannel(roomId:String):Promise<Array<ChatEmote>> {
		return fetchJson('https://7tv.io/v3/users/twitch/$roomId')
			.then(data -> {
				final set:Dynamic = data.emote_set ?? {};
				return sevenTvEmotes(set.emotes);
			});
	}

	static function bttvEmotes(emotes:Null<Array<Dynamic>>):Array<ChatEmote> {
		final result:Array<ChatEmote> = [];
		if (emotes == null) return result;
		for (emote in emotes) {
			result.push({
				name: (emote.code : String),
				url: 'https://cdn.betterttv.net/emote/${emote.id}/2x',
				provider: "bttv",
				isZeroWidth: bttvZeroWidth.contains(emote.code),
			});
		}
		return result;
	}

	static function bttvGlobal():Promise<Array<ChatEmote>> {
		return fetchJson("https://api.betterttv.net/3/cached/emotes/global")
			.then(data -> bttvEmotes(data));
	}

	static function bttvChannel(roomId:String):Promise<Array<ChatEmote>> {
		return fetchJson('https://api.betterttv.net/3/cached/users/twitch/$roomId')
			.then(data -> {
				final emotes:Array<Dynamic> = [];
				final channelEmotes:Null<Array<Dynamic>> = data.channelEmotes;
				final sharedEmotes:Null<Array<Dynamic>> = data.sharedEmotes;
				if (channelEmotes != null) for (emote in channelEmotes) emotes.push(emote);
				if (sharedEmotes != null) for (emote in sharedEmotes) emotes.push(emote);
				return bttvEmotes(emotes);
			});
	}

	static function ffzEmotes(data:Dynamic):Array<ChatEmote> {
		final result:Array<ChatEmote> = [];
		final sets = data.sets ?? {};
		for (setId in Reflect.fields(sets)) {
			final set = Reflect.field(sets, setId);
			final emoticons:Array<Dynamic> = set.emoticons ?? [];
			for (emote in emoticons) {
				final urls = emote.urls ?? {};
				final url:Null<String> = Reflect.field(urls, "2") ?? Reflect.field(urls, "1");
				if (url == null) continue;
				result.push({
					name: (emote.name : String),
					url: url,
					provider: "ffz",
					isZeroWidth: emote.modifier == true,
				});
			}
		}
		return result;
	}

	static function ffzGlobal():Promise<Array<ChatEmote>> {
		return fetchJson("https://api.frankerfacez.com/v1/set/global")
			.then(data -> ffzEmotes(data));
	}

	static function ffzChannel(roomId:String):Promise<Array<ChatEmote>> {
		return fetchJson('https://api.frankerfacez.com/v1/room/id/$roomId')
			.then(data -> ffzEmotes(data));
	}
}

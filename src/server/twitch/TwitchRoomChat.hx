package server.twitch;

import Types.TwitchBadge;
import Types.TwitchChatMessage;
import Types.TwitchMessageFragment;
import haxe.Timer;
import server.twitch.EmoteProvider.ChatEmote;
import server.twitch.TwitchIrc.TwitchPrivMsg;

/**
	Mirrors one Twitch channel's chat into a room: keeps a single anonymous
	IRC connection while the room is occupied, resolves badges and native +
	third-party emotes server-side, and broadcasts render-ready messages.
**/
class TwitchRoomChat {
	static inline var HISTORY_SIZE = 200;
	static inline var DISCONNECT_DELAY = 60 * 1000;
	static inline var CHANNEL_REFRESH_INTERVAL = 60 * 60 * 1000;

	public final channel:String;

	final room:Room;
	final history:Array<TwitchChatMessage> = [];
	var irc:Null<TwitchIrc>;
	var emotes:Map<String, ChatEmote> = [];
	var badges:Map<String, TwitchBadge> = [];
	var globalEmotes:Array<ChatEmote> = [];
	var channelEmotes:Array<ChatEmote> = [];
	var disconnectTimer:Null<Timer>;
	var refreshTimer:Null<Timer>;

	/** Twitch channel id, known once IRC receives ROOMSTATE **/
	public var roomId(default, null):Null<String>;

	public function new(room:Room, channel:String) {
		this.room = room;
		this.channel = channel.toLowerCase();
	}

	public function getHistory():Array<TwitchChatMessage> {
		return history;
	}

	/** Currently known emotes (global + channel), for chat completion. **/
	public function getEmoteList():Array<ChatEmote> {
		return [for (emote in emotes) emote];
	}

	/** Seeds the history buffer, used when restoring persisted room state. **/
	public function setHistory(messages:Array<TwitchChatMessage>):Void {
		history.resize(0);
		for (msg in messages) history.push(msg);
		while (history.length > HISTORY_SIZE) history.shift();
	}

	public function onOccupancyChanged(count:Int):Void {
		if (count > 0) {
			disconnectTimer?.stop();
			disconnectTimer = null;
			start();
		} else {
			disconnectTimer?.stop();
			disconnectTimer = Timer.delay(() -> {
				disconnectTimer = null;
				stop();
			}, DISCONNECT_DELAY);
		}
	}

	function start():Void {
		if (irc != null) return;
		trace('Connecting to Twitch chat #$channel');
		final client = new TwitchIrc(channel);
		irc = client;
		client.onRoomState = id -> {
			if (roomId == id) return;
			roomId = id;
			loadChannelData();
		};
		client.onPrivMsg = handlePrivMsg;
		client.onClearChat = handleClearChat;
		client.onClearMsg = handleClearMsg;
		client.connect();

		EmoteProvider.getGlobalEmotes().then(list -> {
			globalEmotes = list;
			rebuildEmoteMap();
		});
		refreshTimer = new Timer(CHANNEL_REFRESH_INTERVAL);
		refreshTimer.run = loadChannelData;
	}

	public function stop():Void {
		if (irc == null) return;
		trace('Disconnecting from Twitch chat #$channel');
		irc.destroy();
		irc = null;
		refreshTimer?.stop();
		refreshTimer = null;
		disconnectTimer?.stop();
		disconnectTimer = null;
	}

	function loadChannelData():Void {
		final id = roomId ?? return;
		EmoteProvider.getChannelEmotes(id).then(list -> {
			channelEmotes = list;
			rebuildEmoteMap();
		});
		TwitchApi.getBadges(id).then(map -> {
			badges = map;
		});
	}

	function rebuildEmoteMap():Void {
		final map = new Map<String, ChatEmote>();
		for (emote in globalEmotes) map[emote.name] = emote;
		// channel emotes override global ones with the same name
		for (emote in channelEmotes) map[emote.name] = emote;
		emotes = map;
	}

	function utcTimeString():String {
		final date = Date.now();
		final utcTime = date.getTime() + date.getTimezoneOffset() * 60 * 1000;
		return Date.fromTime(utcTime).toString();
	}

	function handlePrivMsg(msg:TwitchPrivMsg):Void {
		final tags = msg.tags;
		final chatMsg:TwitchChatMessage = {
			id: tags["id"] ?? "",
			userName: msg.login,
			displayName: tags["display-name"] ?? msg.login,
			color: tags["color"] ?? "",
			badges: resolveBadges(tags["badges"]),
			fragments: tokenize(msg.text, tags["emotes"]),
			time: utcTimeString(),
		};
		if (msg.isAction) chatMsg.isAction = true;
		history.push(chatMsg);
		if (history.length > HISTORY_SIZE) history.shift();
		room.broadcast({
			type: TwitchMessage,
			twitchMessage: chatMsg
		});
	}

	function handleClearChat(login:Null<String>):Void {
		if (login == null) {
			history.resize(0);
			room.broadcast({type: ClearChat});
			return;
		}
		var i = history.length - 1;
		while (i >= 0) {
			if (history[i].userName == login) history.splice(i, 1);
			i--;
		}
		room.broadcast({
			type: TwitchClearUser,
			twitchClearUser: {
				userName: login
			}
		});
	}

	function handleClearMsg(id:String):Void {
		final msg = history.find(item -> item.id == id);
		if (msg != null) history.remove(msg);
		room.broadcast({
			type: TwitchDeleteMessage,
			twitchDeleteMessage: {
				id: id
			}
		});
	}

	function resolveBadges(badgesTag:Null<String>):Array<TwitchBadge> {
		final result:Array<TwitchBadge> = [];
		if (badgesTag == null || badgesTag.length == 0) return result;
		for (key in badgesTag.split(",")) {
			final badge = badges[key] ?? continue;
			result.push(badge);
		}
		return result;
	}

	/**
		Splits message text into text/emote fragments. Native Twitch emotes come
		from the IRC `emotes` tag whose ranges are in Unicode code points, so the
		text is walked as code points, not UTF-16 units.
	**/
	function tokenize(text:String, emotesTag:Null<String>):Array<TwitchMessageFragment> {
		final nativeStarts:Map<Int, {id:String, end:Int}> = [];
		if (emotesTag != null && emotesTag.length > 0) {
			for (part in emotesTag.split("/")) {
				final sep = part.indexOf(":");
				if (sep == -1) continue;
				final id = part.substring(0, sep);
				for (range in part.substr(sep + 1).split(",")) {
					final bounds = range.split("-");
					final start = Std.parseInt(bounds[0]) ?? continue;
					final end = Std.parseInt(bounds[1]) ?? continue;
					nativeStarts[start] = {id: id, end: end};
				}
			}
		}

		final cps:Array<String> = js.Syntax.code("Array.from({0})", text);
		final fragments:Array<TwitchMessageFragment> = [];
		var textBuf = "";

		function flushText():Void {
			if (textBuf.length == 0) return;
			fragments.push({type: "text", text: textBuf});
			textBuf = "";
		}

		function pushEmote(name:String, url:String, provider:String, isZeroWidth:Bool):Void {
			// zero-width emotes stack onto the directly preceding emote
			if (isZeroWidth && textBuf.trim().length == 0) {
				final last = fragments[fragments.length - 1];
				if (last != null && last.type == "emote") {
					textBuf = ""; // drop the separating space
					last.overlays ??= [];
					last.overlays.push({url: url, title: name});
					return;
				}
			}
			flushText();
			fragments.push({
				type: "emote",
				text: name,
				url: url,
				provider: provider
			});
		}

		var i = 0;
		while (i < cps.length) {
			if (cps[i] == " ") {
				textBuf += " ";
				i++;
				continue;
			}
			final native = nativeStarts[i];
			if (native != null && native.end < cps.length) {
				final name = cps.slice(i, native.end + 1).join("");
				pushEmote(name, twitchEmoteUrl(native.id), "twitch", false);
				i = native.end + 1;
				continue;
			}
			var j = i;
			while (j < cps.length && cps[j] != " ") j++;
			final word = cps.slice(i, j).join("");
			final emote = emotes[word];
			if (emote != null) {
				pushEmote(word, emote.url, emote.provider, emote.isZeroWidth);
			} else {
				textBuf += word;
			}
			i = j;
		}
		flushText();
		return fragments;
	}

	function twitchEmoteUrl(id:String):String {
		return 'https://static-cdn.jtvnw.net/emoticons/v2/$id/default/dark/2.0';
	}
}

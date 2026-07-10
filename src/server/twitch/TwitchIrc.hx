package server.twitch;

import haxe.Timer;
import js.node.Buffer;
import js.npm.ws.WebSocket;

typedef TwitchPrivMsg = {
	tags:Map<String, String>,
	login:String,
	text:String,
	isAction:Bool
}

/**
	Minimal anonymous Twitch IRC (IRCv3 over WebSocket) client for one channel.
	Read-only: authenticates as a `justinfan` guest, so no credentials needed.
**/
class TwitchIrc {
	static inline var IRC_URL = "wss://irc-ws.chat.twitch.tv:443";
	static inline var MAX_RECONNECT_DELAY = 60 * 1000;

	public final channel:String;
	public var roomId(default, null):Null<String>;

	public dynamic function onPrivMsg(msg:TwitchPrivMsg):Void {}

	/** `login` is `null` when the whole chat was cleared **/
	public dynamic function onClearChat(login:Null<String>):Void {}

	public dynamic function onClearMsg(targetMsgId:String):Void {}

	public dynamic function onRoomState(roomId:String):Void {}

	var ws:Null<WebSocket>;
	var destroyed = false;
	var reconnectDelay = 1000;

	public function new(channel:String) {
		this.channel = channel.toLowerCase();
	}

	public function connect():Void {
		destroyed = false;
		open();
	}

	public function destroy():Void {
		destroyed = true;
		ws?.terminate();
		ws = null;
	}

	function open():Void {
		final socket = new WebSocket(IRC_URL);
		ws = socket;
		socket.on("open", () -> {
			reconnectDelay = 1000;
			socket.send("CAP REQ :twitch.tv/tags twitch.tv/commands", null);
			socket.send("PASS SCHMOOPIIE", null);
			socket.send('NICK justinfan${1000 + Std.random(80000)}', null);
			socket.send('JOIN #$channel', null);
		});
		socket.on("message", (data:Buffer) -> {
			for (line in '$data'.split("\r\n")) {
				if (line.length == 0) continue;
				try {
					handleLine(socket, line);
				} catch (e) {
					trace('Twitch IRC parse error ($channel): $e');
				}
			}
		});
		socket.on("close", (code, reason) -> {
			if (ws == socket) scheduleReconnect();
		});
		socket.on("error", err -> {
			trace('Twitch IRC error ($channel): $err');
		});
	}

	function scheduleReconnect():Void {
		if (destroyed) return;
		trace('Twitch IRC disconnected ($channel), reconnecting in ${reconnectDelay}ms');
		Timer.delay(() -> {
			if (!destroyed) open();
		}, reconnectDelay);
		reconnectDelay = Std.int(Math.min(reconnectDelay * 2, MAX_RECONNECT_DELAY));
	}

	function handleLine(socket:WebSocket, line:String):Void {
		if (line.startsWith("PING")) {
			socket.send("PONG :tmi.twitch.tv", null);
			return;
		}

		// [@tags ][:prefix ]COMMAND [params][ :trailing]
		var rest = line;
		var tags:Map<String, String> = [];
		if (rest.startsWith("@")) {
			final sp = rest.indexOf(" ");
			tags = parseTags(rest.substring(1, sp));
			rest = rest.substr(sp + 1);
		}
		var prefix = "";
		if (rest.startsWith(":")) {
			final sp = rest.indexOf(" ");
			prefix = rest.substring(1, sp);
			rest = rest.substr(sp + 1);
		}
		var trailing:Null<String> = null;
		final trailingPos = rest.indexOf(" :");
		if (trailingPos != -1) {
			trailing = rest.substr(trailingPos + 2);
			rest = rest.substring(0, trailingPos);
		}
		final parts = rest.trim().split(" ");
		final command = parts[0];

		switch command {
			case "PRIVMSG":
				var text = trailing ?? "";
				var isAction = false;
				// /me messages are wrapped in CTCP ACTION markers
				if (text.startsWith("\x01ACTION ") && text.endsWith("\x01")) {
					text = text.substring(8, text.length - 1);
					isAction = true;
				}
				final login = prefix.split("!")[0];
				onPrivMsg({
					tags: tags,
					login: login,
					text: text,
					isAction: isAction
				});
			case "CLEARCHAT":
				onClearChat(trailing);
			case "CLEARMSG":
				final id = tags["target-msg-id"] ?? return;
				onClearMsg(id);
			case "ROOMSTATE":
				final id = tags["room-id"] ?? return;
				roomId = id;
				onRoomState(id);
			case "RECONNECT":
				// Twitch asks clients to reconnect; close triggers backoff loop
				socket.terminate();
				if (ws == socket) scheduleReconnect();
			case _:
		}
	}

	function parseTags(raw:String):Map<String, String> {
		final tags:Map<String, String> = [];
		for (part in raw.split(";")) {
			final eq = part.indexOf("=");
			if (eq == -1) {
				tags[part] = "";
				continue;
			}
			tags[part.substring(0, eq)] = unescapeTagValue(part.substr(eq + 1));
		}
		return tags;
	}

	function unescapeTagValue(value:String):String {
		if (!value.contains("\\")) return value;
		final buf = new StringBuf();
		var i = 0;
		while (i < value.length) {
			final c = value.charAt(i);
			if (c != "\\" || i == value.length - 1) {
				buf.add(c);
				i++;
				continue;
			}
			switch value.charAt(i + 1) {
				case ":": buf.add(";");
				case "s": buf.add(" ");
				case "\\": buf.add("\\");
				case "r": buf.add("\r");
				case "n": buf.add("\n");
				case other: buf.add(other);
			}
			i += 2;
		}
		return buf.toString();
	}
}

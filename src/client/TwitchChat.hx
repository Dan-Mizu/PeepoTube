package client;

import Types.RoomInfo;
import Types.TwitchChatMessage;
import Types.TwitchMessageFragment;
import js.Browser.document;
import js.html.Element;
import js.html.InputElement;

/**
	Renders mirrored Twitch chat messages. Everything is built with DOM APIs
	(no innerHTML) since the content comes from a third-party chat.
**/
class TwitchChat {
	/** Fallback palette Twitch assigns to users without a chosen color **/
	static final defaultColors = [
		"#FF0000", "#0000FF", "#00FF00", "#B22222", "#FF7F50",
		"#9ACD32", "#FF4500", "#2E8B57", "#DAA520", "#D2691E",
		"#5F9EA0", "#1E90FF", "#FF69B4", "#8A2BE2", "#00FF7F",
	];

	final main:Main;

	public final roomInfo:RoomInfo;
	public final twitchUser:Null<{displayName:String, color:String}>;

	public function new(main:Main, roomInfo:RoomInfo,
			?twitchUser:{displayName:String, color:String}) {
		this.main = main;
		this.roomInfo = roomInfo;
		this.twitchUser = twitchUser;
		initUi();
	}

	function initUi():Void {
		// app emote picker is useless in mirrored chat
		final smilesBtn = document.getElementById("smilesbtn");
		if (smilesBtn != null) smilesBtn.style.display = "none";
		final chatline:InputElement = cast document.getElementById("chatline");
		if (twitchUser != null) {
			chatline.disabled = false;
			chatline.placeholder = 'Chat as ${twitchUser.displayName}';
		} else {
			chatline.disabled = true;
			chatline.placeholder = "Sign in with Twitch to chat";
		}
	}

	public function renderHistory(messages:Array<TwitchChatMessage>):Void {
		for (msg in messages) addMessage(msg);
	}

	public function addMessage(msg:TwitchChatMessage):Void {
		main.chatCompletion?.addUser(msg.displayName);
		main.appendChatMessage(buildMessageDiv(msg));
	}

	public function onDeleteMessage(id:String):Void {
		markDeleted('[data-twitch-id="$id"]');
	}

	public function onClearUser(userName:String):Void {
		markDeleted('[data-twitch-login="$userName"]');
	}

	function markDeleted(selector:String):Void {
		final nodes = document.querySelectorAll(selector);
		for (i in 0...nodes.length) {
			final el:Element = cast nodes.item(i);
			el.classList.add("twitch-deleted");
		}
	}

	function buildMessageDiv(msg:TwitchChatMessage):Element {
		final div = document.createDivElement();
		div.className = "twitch-msg";
		if (msg.id.length > 0) div.setAttribute("data-twitch-id", msg.id);
		div.setAttribute("data-twitch-login", msg.userName);

		for (badge in msg.badges) {
			final img = document.createImageElement();
			img.className = "twitch-badge";
			img.src = badge.url;
			img.title = badge.title;
			img.alt = badge.title;
			div.appendChild(img);
		}

		final name = document.createSpanElement();
		name.className = "twitch-name chat-mention-name";
		name.textContent = msg.displayName;
		name.style.color = userColor(msg);
		name.onclick = e -> main.insertMention(msg.displayName);
		div.appendChild(name);

		final text = document.createSpanElement();
		text.className = "twitch-text";
		if (msg.isAction == true) {
			// /me messages are italic and colored like the name
			text.classList.add("twitch-action");
			text.style.color = userColor(msg);
			div.appendChild(document.createTextNode(" "));
		} else {
			final colon = document.createSpanElement();
			colon.className = "twitch-colon";
			colon.textContent = ": ";
			div.appendChild(colon);
		}
		for (fragment in msg.fragments) {
			if (fragment.type == "emote") {
				text.appendChild(buildEmote(fragment));
			} else {
				appendTextWithLinks(text, fragment.text);
			}
		}
		div.appendChild(text);
		return div;
	}

	final matchUrl = ~/https?:\/\/[^\s]+/;

	/** Appends text, turning urls into clickable links. **/
	function appendTextWithLinks(parent:Element, text:String):Void {
		var rest = text;
		while (matchUrl.match(rest)) {
			final pos = matchUrl.matchedPos();
			if (pos.pos > 0) {
				parent.appendChild(document.createTextNode(rest.substr(0, pos.pos)));
			}
			final url = matchUrl.matched(0);
			final link = document.createAnchorElement();
			link.href = url;
			link.target = "_blank";
			link.rel = "noreferrer noopener";
			link.textContent = url;
			parent.appendChild(link);
			rest = rest.substr(pos.pos + pos.len);
		}
		if (rest.length > 0) parent.appendChild(document.createTextNode(rest));
	}

	function buildEmote(fragment:TwitchMessageFragment):Element {
		final wrap = document.createSpanElement();
		wrap.className = "twitch-emote-wrap";
		final img = document.createImageElement();
		img.className = "twitch-emote";
		img.src = fragment.url;
		img.alt = fragment.text;
		wrap.appendChild(img);
		var title = '${fragment.text} (${fragment.provider})';
		if (fragment.overlays != null) {
			for (overlay in fragment.overlays) {
				final overlayImg = document.createImageElement();
				overlayImg.className = "twitch-emote twitch-emote-overlay";
				overlayImg.src = overlay.url;
				overlayImg.alt = overlay.title;
				title += ' + ${overlay.title}';
				wrap.appendChild(overlayImg);
			}
		}
		wrap.title = title;
		return wrap;
	}

	function userColor(msg:TwitchChatMessage):String {
		if (msg.color != null && msg.color.length > 0) return msg.color;
		var hash = 0;
		final name = msg.userName;
		for (i in 0...name.length) {
			hash = ((hash << 5) - hash + name.charCodeAt(i)) | 0;
		}
		if (hash < 0) hash = -hash;
		return defaultColors[hash % defaultColors.length];
	}
}

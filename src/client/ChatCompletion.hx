package client;

import js.Browser.document;
import js.html.Element;
import js.html.InputElement;
import js.html.KeyboardEvent;

private typedef Suggestion = {
	/** Inserted into the input **/
	text:String,
	label:String,
	?imageUrl:String,
}

/**
	Chatterino-style completion for the chat input: `@name` suggests recent
	chatters and room users, plain words suggest emotes (with previews).
	Tab / Enter accept, arrows navigate, Esc closes.
**/
class ChatCompletion {
	static inline var MAX_ITEMS = 8;

	final main:Main;
	final input:InputElement;
	final popup:Element;
	/** Recent chatters seen in mirrored twitch chat **/
	final twitchChatters:Array<String> = [];
	var emotes:Array<{name:String, url:String}> = [];
	var emotesRequested = false;
	var suggestions:Array<Suggestion> = [];
	var selected = 0;
	var wordStart = 0;

	public function new(main:Main) {
		this.main = main;
		input = cast document.getElementById("chatline");
		final chatbox = document.getElementById("chatbox");
		popup = document.createDivElement();
		popup.id = "chat-suggestions";
		popup.style.display = "none";
		chatbox.appendChild(popup);

		// capture phase, so open popups win over InputWithHistory keys
		chatbox.addEventListener("keydown", onKeyDown, true);
		input.addEventListener("input", e -> update());
		input.addEventListener("blur", e -> hide());
	}

	/** Remembers a chatter name for `@` completion (twitch rooms). **/
	public function addUser(name:String):Void {
		if (twitchChatters.contains(name)) return;
		twitchChatters.push(name);
		if (twitchChatters.length > 500) twitchChatters.shift();
	}

	function loadEmotes():Void {
		if (emotesRequested) return;
		emotesRequested = true;
		final slug = js.Browser.location.pathname.substr(1);
		final onData = (data:Dynamic) -> {
			final list:Array<Dynamic> = data.emotes ?? [];
			emotes = [
				for (emote in list) {name: (emote.name : String), url: (emote.url : String)}
			];
		};
		js.Syntax.code(
			"fetch({0}).then(r => r.json()).then(d => {1}(d)).catch(() => {})",
			'/api/emotes?room=$slug', onData
		);
	}

	function isVisible():Bool {
		return popup.style.display != "none";
	}

	function currentWord():{start:Int, text:String} {
		final caret = input.selectionStart ?? input.value.length;
		final beforeCaret = input.value.substring(0, caret);
		final start = beforeCaret.lastIndexOf(" ") + 1;
		return {start: start, text: beforeCaret.substring(start)};
	}

	function update():Void {
		if (input.disabled) {
			hide();
			return;
		}
		final word = currentWord();
		if (word.text.startsWith("@") && word.text.length >= 2) {
			buildUserSuggestions(word.text.substr(1));
		} else if (word.text.length >= 2) {
			loadEmotes();
			buildEmoteSuggestions(word.text);
		} else {
			hide();
			return;
		}
		wordStart = word.start;
		render();
	}

	function buildUserSuggestions(prefix:String):Void {
		final lc = prefix.toLowerCase();
		final names:Array<String> = [];
		function push(name:String):Void {
			if (names.length >= MAX_ITEMS) return;
			if (!name.toLowerCase().startsWith(lc)) return;
			if (names.exists(item -> item.toLowerCase() == name.toLowerCase())) return;
			names.push(name);
		}
		for (name in twitchChatters) push(name);
		for (name in main.getClientNames()) push(name);
		suggestions = [
			for (name in names) {text: '@$name', label: '@$name'}
		];
	}

	function buildEmoteSuggestions(prefix:String):Void {
		final lc = prefix.toLowerCase();
		final startsWith:Array<{name:String, url:String}> = [];
		final contains:Array<{name:String, url:String}> = [];
		for (emote in emotes) {
			final name = emote.name.toLowerCase();
			if (name.startsWith(lc)) startsWith.push(emote);
			else if (name.contains(lc)) contains.push(emote);
			if (startsWith.length >= MAX_ITEMS) break;
		}
		final list = startsWith.concat(contains).slice(0, MAX_ITEMS);
		suggestions = [
			for (emote in list) {text: emote.name, label: emote.name, imageUrl: emote.url}
		];
	}

	function render():Void {
		if (suggestions.length == 0) {
			hide();
			return;
		}
		selected = 0;
		popup.textContent = "";
		for (i => suggestion in suggestions) {
			final item = document.createDivElement();
			item.className = "chat-suggestion" + (i == selected ? " selected" : "");
			if (suggestion.imageUrl != null) {
				final img = document.createImageElement();
				img.src = suggestion.imageUrl;
				img.setAttribute("loading", "lazy");
				item.appendChild(img);
			}
			final label = document.createSpanElement();
			label.textContent = suggestion.label;
			item.appendChild(label);
			// pointerdown so the input does not lose focus before accepting
			item.onpointerdown = e -> {
				e.preventDefault();
				accept(i);
			}
			popup.appendChild(item);
		}
		popup.style.display = "";
	}

	function hide():Void {
		popup.style.display = "none";
		suggestions = [];
	}

	function move(delta:Int):Void {
		selected = (selected + delta + suggestions.length) % suggestions.length;
		for (i in 0...popup.children.length) {
			popup.children[i].classList.toggle("selected", i == selected);
		}
	}

	function accept(index:Int):Void {
		final suggestion = suggestions[index] ?? return;
		final value = input.value;
		final caret = input.selectionStart ?? value.length;
		final before = value.substring(0, wordStart) + suggestion.text + " ";
		input.value = before + value.substring(caret);
		input.setSelectionRange(before.length, before.length);
		hide();
		input.focus();
	}

	function onKeyDown(e:KeyboardEvent):Void {
		final key:KeyCode = cast e.keyCode;
		if (!isVisible()) {
			// bare Tab completes the current word to the best match
			if (key == Tab && !input.disabled && input.value.length > 0) {
				update();
				if (isVisible()) {
					accept(0);
					e.preventDefault();
					e.stopPropagation();
				}
			}
			return;
		}
		switch (key) {
			case Tab | Return:
				accept(selected);
				e.preventDefault();
				e.stopPropagation();
			case Up:
				move(-1);
				e.preventDefault();
				e.stopPropagation();
			case Down:
				move(1);
				e.preventDefault();
				e.stopPropagation();
			case Escape:
				hide();
				e.preventDefault();
				e.stopPropagation();
			case _:
		}
	}
}

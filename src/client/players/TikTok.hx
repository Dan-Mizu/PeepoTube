package client.players;

import Types.PlayerType;
import Types.VideoData;
import Types.VideoDataRequest;
import Types.VideoItem;
import client.Main.getEl;
import haxe.Http;
import haxe.Json;
import haxe.Timer;
import js.Browser.document;
import js.Browser.window;
import js.html.Element;
import js.html.IFrameElement;
import js.html.MessageEvent;

/**
	TikTok videos through the embed player (tiktok.com/player/v1) and its
	postMessage API: play/pause/seekTo out, onCurrentTime/onStateChange in.
**/
class TikTok implements IPlayer {
	static inline var PLAYER_ORIGIN = "https://www.tiktok.com";

	final matchVideo = ~/tiktok\.com\/@[\w.-]+\/video\/(\d+)/;
	final matchPlayerUrl = ~/tiktok\.com\/player\/v1\/(\d+)/;

	final main:Main;
	final player:Player;
	final playerEl:Element = getEl("#ytapiplayer");
	var video:Null<Element>;
	var iframe:Null<IFrameElement>;
	var isLoaded = false;
	var isPausedState = true;
	var currentTime = 0.0;
	var lastTimeStamp = 0.0;
	var duration = 0.0;
	var messageListener:Null<(e:MessageEvent) -> Void>;

	public function new(main:Main, player:Player) {
		this.main = main;
		this.player = player;
	}

	public function getPlayerType():PlayerType {
		return TikTokType;
	}

	public function isSupportedLink(url:String):Bool {
		return matchVideo.match(url) || matchPlayerUrl.match(url);
	}

	function extractVideoId(url:String):String {
		if (matchVideo.match(url)) return matchVideo.matched(1);
		if (matchPlayerUrl.match(url)) return matchPlayerUrl.matched(1);
		return "";
	}

	function playerUrl(id:String, autoplay:Bool):String {
		final mute = main.isAutoplayAllowed() ? "0" : "1";
		final play = autoplay ? "1" : "0";
		return '$PLAYER_ORIGIN/player/v1/$id?autoplay=$play&muted=$mute&controls=1&rel=0&description=0&loop=0';
	}

	public function getVideoData(data:VideoDataRequest, callback:(data:VideoData) -> Void):Void {
		final id = extractVideoId(data.url);
		if (id == "") {
			callback({duration: 0});
			return;
		}
		getOembedTitle(data.url, title -> {
			probeDuration(id, foundDuration -> {
				if (foundDuration <= 0) {
					callback({duration: 0});
					return;
				}
				callback({
					duration: foundDuration,
					title: title ?? "TikTok",
				});
			});
		});
	}

	function getOembedTitle(url:String, callback:(title:Null<String>) -> Void):Void {
		// proxied through our server: tracking protection in browsers
		// (firefox etp, ad blockers) blocks direct requests to tiktok.com
		final http = new Http('/api/tiktok/media?url=${StringTools.urlEncode(url)}');
		http.onData = text -> {
			try {
				final json = Json.parse(text);
				final title:Null<String> = json.title;
				if (title == null || title.length == 0) {
					callback(json.authorName != null ? 'TikTok by ${json.authorName}' : null);
					return;
				}
				callback(title.length > 80 ? title.substr(0, 77) + "..." : title);
			} catch (e) {
				callback(null);
			}
		}
		http.onError = msg -> callback(null);
		http.request();
	}

	/** Loads a hidden muted player to read the video duration. **/
	function probeDuration(id:String, callback:(duration:Float) -> Void):Void {
		final probe = document.createIFrameElement();
		probe.style.display = "none";
		probe.src = '$PLAYER_ORIGIN/player/v1/$id?autoplay=1&muted=1&controls=0';
		var done = false;
		var listener:(e:MessageEvent) -> Void = null;
		function finish(result:Float):Void {
			if (done) return;
			done = true;
			window.removeEventListener("message", listener);
			if (document.body.contains(probe)) document.body.removeChild(probe);
			callback(result);
		}
		listener = (e:MessageEvent) -> {
			if (e.source != probe.contentWindow) return;
			final data:Dynamic = e.data;
			if (data == null || data.type == null) return;
			final value:Dynamic = data.value ?? {};
			final foundDuration:Null<Float> = value.duration;
			if (foundDuration != null && foundDuration > 0) finish(foundDuration);
		};
		window.addEventListener("message", listener);
		document.body.appendChild(probe);
		Timer.delay(() -> finish(0), 12000);
	}

	function postToPlayer(type:String, ?value:Dynamic):Void {
		if (iframe == null || iframe.contentWindow == null) return;
		final msg:Dynamic = {
			type: type,
			"x-tiktok-player": true,
		};
		if (value != null) msg.value = value;
		iframe.contentWindow.postMessage(msg, PLAYER_ORIGIN);
	}

	public function loadVideo(item:VideoItem):Void {
		removeVideo();
		isLoaded = false;
		isPausedState = true;
		currentTime = 0;
		duration = item.duration;
		final id = extractVideoId(item.url);
		video = document.createDivElement();
		video.id = "videoplayer";
		video.classList.add("tiktok-player");
		iframe = document.createIFrameElement();
		iframe.setAttribute("allow", "autoplay; fullscreen");
		iframe.src = playerUrl(id, true);
		video.appendChild(iframe);
		playerEl.appendChild(video);

		messageListener = (e:MessageEvent) -> {
			if (iframe == null || e.source != iframe.contentWindow) return;
			final data:Dynamic = e.data;
			if (data == null || data.type == null) return;
			switch (data.type : String) {
				case "onPlayerReady":
					if (!isLoaded) {
						isLoaded = true;
						player.onCanBePlayed();
					}
				case "onStateChange":
					final state:Null<Int> = data.value;
					switch state {
						case 1:
							if (!isLoaded) {
								isLoaded = true;
								player.onCanBePlayed();
							}
							isPausedState = false;
							player.onPlay();
						case 2:
							isPausedState = true;
							player.onPause();
						case _:
					}
				case "onCurrentTime":
					final value:Dynamic = data.value ?? {};
					final time:Null<Float> = value.currentTime;
					if (time != null) {
						currentTime = time;
						lastTimeStamp = Timer.stamp();
					}
				case _:
			}
		};
		window.addEventListener("message", messageListener);
	}

	public function removeVideo():Void {
		if (video == null) return;
		isLoaded = false;
		if (messageListener != null) {
			window.removeEventListener("message", messageListener);
			messageListener = null;
		}
		if (playerEl.contains(video)) playerEl.removeChild(video);
		video = null;
		iframe = null;
	}

	public function isVideoLoaded():Bool {
		return isLoaded;
	}

	public function play():Void {
		postToPlayer("play");
	}

	public function pause():Void {
		postToPlayer("pause");
	}

	public function isPaused():Bool {
		return isPausedState;
	}

	public function getTime():Float {
		if (isPausedState) return currentTime;
		return currentTime + (Timer.stamp() - lastTimeStamp);
	}

	public function setTime(time:Float):Void {
		// seekTo takes seconds
		postToPlayer("seekTo", time);
		currentTime = time;
		lastTimeStamp = Timer.stamp();
	}

	public function getPlaybackRate():Float {
		return 1;
	}

	public function setPlaybackRate(rate:Float):Void {}

	public function getVolume():Float {
		return 1;
	}

	public function setVolume(volume:Float):Void {}

	public function unmute():Void {
		postToPlayer("unMute");
	}
}

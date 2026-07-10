package client.players;

import Types.PlayerType;
import Types.VideoData;
import Types.VideoDataRequest;
import Types.VideoItem;
import client.Main.getEl;
import haxe.Http;
import haxe.Json;
import js.Browser.document;
import js.Browser;
import js.html.Element;

/**
	Twitch VODs and live channels, synced through the Twitch embed JS API.
	Clips have no playback API, so they are handed off to the iframe player
	with their real duration.
**/
class Twitch implements IPlayer {
	static inline var EMBED_API_URL = "https://player.twitch.tv/js/embed/v1.js";

	static var isApiLoaded = false;
	static var isApiLoading = false;
	static final apiCallbacks:Array<() -> Void> = [];

	final matchVod = ~/twitch\.tv\/videos\/(\d+)/;
	// (?!embed\b) keeps this from matching our own clip embed iframe html
	final matchClip = ~/(?:clips\.twitch\.tv\/(?!embed\b)|twitch\.tv\/\w+\/clip\/)([A-Za-z0-9_-]+)/;
	final matchChannel = ~/^(?:https?:\/\/)?(?:www\.|m\.)?twitch\.tv\/([A-Za-z0-9_]{2,25})\/?(?:\?.*)?$/;

	final main:Main;
	final player:Player;
	final playerEl:Element = getEl("#ytapiplayer");
	var video:Null<Element>;
	var twitch:Dynamic;
	var isLoaded = false;
	var isPausedState = false;

	public function new(main:Main, player:Player) {
		this.main = main;
		this.player = player;
	}

	public function getPlayerType():PlayerType {
		return TwitchType;
	}

	public function isSupportedLink(url:String):Bool {
		if (matchVod.match(url)) return true;
		if (matchClip.match(url)) return true;
		if (isChannelLink(url)) return true;
		return false;
	}

	function isChannelLink(url:String):Bool {
		if (!matchChannel.match(url)) return false;
		// twitch.tv/videos and other special paths are not channels
		final name = matchChannel.matched(1).toLowerCase();
		return name != "videos" && name != "directory" && name != "downloads";
	}

	static function loadApi(callback:() -> Void):Void {
		if (isApiLoaded) {
			callback();
			return;
		}
		apiCallbacks.push(callback);
		if (isApiLoading) return;
		isApiLoading = true;
		final script = document.createScriptElement();
		script.src = EMBED_API_URL;
		script.onload = () -> {
			isApiLoaded = true;
			while (apiCallbacks.length > 0) apiCallbacks.shift()();
		}
		document.head.appendChild(script);
	}

	public function getVideoData(data:VideoDataRequest, callback:(data:VideoData) -> Void):Void {
		if (matchVod.match(data.url)) {
			final id = matchVod.matched(1);
			serverMediaInfo('video=$id', info -> {
				if (info != null && info.duration > 0) {
					callback({duration: info.duration, title: info.title});
					return;
				}
				// no helix on the server: probe duration with a hidden player
				probeVodDuration(id, callback);
			});
			return;
		}
		if (matchClip.match(data.url)) {
			final id = matchClip.matched(1);
			serverMediaInfo('clip=$id', info -> {
				final hostname = Browser.location.hostname;
				final duration = info?.duration ?? 30.0;
				callback({
					duration: duration + 1,
					title: info?.title ?? "Twitch clip",
					url: '<iframe src="https://clips.twitch.tv/embed?clip=$id&parent=$hostname&autoplay=true" frameborder="0" allowfullscreen allow="autoplay"></iframe>',
					playerType: IframeType,
				});
			});
			return;
		}
		if (isChannelLink(data.url)) {
			final channel = matchChannel.matched(1).toLowerCase();
			serverMediaInfo('channel=$channel', info -> {
				callback({
					duration: 99 * 60 * 60,
					title: info?.title ?? 'Twitch: $channel',
				});
			});
			return;
		}
		callback({duration: 0});
	}

	function serverMediaInfo(query:String,
			callback:(info:Null<{title:String, ?duration:Float}>) -> Void):Void {
		final http = new Http('/api/twitch/media?$query');
		http.onData = text -> {
			try {
				callback(Json.parse(text));
			} catch (e) {
				callback(null);
			}
		}
		http.onError = msg -> callback(null);
		http.request();
	}

	function probeVodDuration(id:String, callback:(data:VideoData) -> Void):Void {
		loadApi(() -> {
			final probe = document.createDivElement();
			probe.id = "twitch-probe-player";
			probe.style.display = "none";
			playerEl.appendChild(probe);
			final options:Dynamic = {
				video: id,
				width: 64,
				height: 36,
				muted: true,
				autoplay: false,
				parent: [Browser.location.hostname],
			};
			final tempPlayer:Dynamic = js.Syntax.code(
				"new window.Twitch.Player({0}, {1})", probe.id, options);
			var done = false;
			function finish(duration:Float):Void {
				if (done) return;
				done = true;
				if (playerEl.contains(probe)) playerEl.removeChild(probe);
				if (duration > 0) callback({duration: duration, title: "Twitch VOD"});
				else callback({duration: 0});
			}
			tempPlayer.addEventListener("ready", () -> {
				haxe.Timer.delay(() -> {
					final duration:Null<Float> = tempPlayer.getDuration();
					finish(duration ?? 0);
				}, 500);
			});
			haxe.Timer.delay(() -> finish(0), 10000);
		});
	}

	public function loadVideo(item:VideoItem):Void {
		loadApi(() -> {
			removeVideo();
			isLoaded = false;
			video = document.createDivElement();
			video.id = "videoplayer";
			playerEl.appendChild(video);

			final options:Dynamic = {
				width: "100%",
				height: "100%",
				muted: !main.isAutoplayAllowed(),
				autoplay: true,
				parent: [Browser.location.hostname],
			};
			if (matchVod.match(item.url)) {
				options.video = matchVod.matched(1);
			} else if (isChannelLink(item.url)) {
				options.channel = matchChannel.matched(1).toLowerCase();
			}
			twitch = js.Syntax.code("new window.Twitch.Player({0}, {1})", video.id, options);
			twitch.addEventListener("ready", () -> {
				if (main.lastState.paused) twitch.pause();
				isLoaded = true;
				player.onCanBePlayed();
			});
			twitch.addEventListener("play", () -> {
				isPausedState = false;
				if (!isLoaded) {
					isLoaded = true;
					player.onCanBePlayed();
				}
				player.onPlay();
			});
			twitch.addEventListener("pause", () -> {
				isPausedState = true;
				player.onPause();
			});
			twitch.addEventListener("seek", () -> {
				player.onSetTime();
			});
		});
	}

	public function removeVideo():Void {
		if (video == null) return;
		isLoaded = false;
		if (twitch != null && twitch.destroy != null) twitch.destroy();
		twitch = null;
		if (playerEl.contains(video)) playerEl.removeChild(video);
		video = null;
	}

	public function isVideoLoaded():Bool {
		return isLoaded;
	}

	public function play():Void {
		if (twitch == null) return;
		twitch.play();
	}

	public function pause():Void {
		if (twitch == null) return;
		twitch.pause();
	}

	public function isPaused():Bool {
		if (twitch == null) return isPausedState;
		final paused:Null<Bool> = twitch.isPaused();
		return paused ?? isPausedState;
	}

	public function getTime():Float {
		if (twitch == null) return 0;
		final time:Null<Float> = twitch.getCurrentTime();
		return time ?? 0;
	}

	public function setTime(time:Float):Void {
		if (twitch == null) return;
		twitch.seek(time);
	}

	public function getPlaybackRate():Float {
		return 1;
	}

	public function setPlaybackRate(rate:Float):Void {}

	public function getVolume():Float {
		if (twitch == null) return 1;
		final muted:Null<Bool> = twitch.getMuted();
		if (muted == true) return 0;
		final volume:Null<Float> = twitch.getVolume();
		return volume ?? 1;
	}

	public function setVolume(volume:Float):Void {
		if (twitch == null) return;
		twitch.setVolume(volume);
	}

	public function unmute():Void {
		if (twitch == null) return;
		twitch.setMuted(false);
	}
}

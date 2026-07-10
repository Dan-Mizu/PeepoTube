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

/**
	Spotify tracks and podcast episodes via the official iFrame API
	(album art + play controls, like the Spotify share visuals).
	Viewers logged into Spotify Premium in the browser get full tracks;
	everyone else gets the 30 second preview.
**/
class Spotify implements IPlayer {
	static inline var IFRAME_API_URL = "https://open.spotify.com/embed/iframe-api/v1";

	static var iframeApi:Dynamic;
	static var isApiLoading = false;
	static final apiCallbacks:Array<() -> Void> = [];

	final matchUri = ~/open\.spotify\.com\/(?:intl-[a-z-]+\/)?(track|episode)\/([A-Za-z0-9]+)/;

	final main:Main;
	final player:Player;
	final playerEl:Element = getEl("#ytapiplayer");
	var video:Null<Element>;
	var controller:Dynamic;
	var isLoaded = false;
	// position is event-driven: track it from playback_update messages
	var lastPositionMs = 0.0;
	var lastUpdateStamp = 0.0;
	var isPausedState = true;
	var hasStarted = false;

	public function new(main:Main, player:Player) {
		this.main = main;
		this.player = player;
	}

	public function getPlayerType():PlayerType {
		return SpotifyType;
	}

	public function isSupportedLink(url:String):Bool {
		return matchUri.match(url);
	}

	function spotifyUri(url:String):String {
		matchUri.match(url);
		return 'spotify:${matchUri.matched(1)}:${matchUri.matched(2)}';
	}

	static function loadApi(callback:() -> Void):Void {
		if (iframeApi != null) {
			callback();
			return;
		}
		apiCallbacks.push(callback);
		if (isApiLoading) return;
		isApiLoading = true;
		(window : Dynamic).onSpotifyIframeApiReady = (api:Dynamic) -> {
			iframeApi = api;
			while (apiCallbacks.length > 0) apiCallbacks.shift()();
		};
		final script = document.createScriptElement();
		script.src = IFRAME_API_URL;
		document.head.appendChild(script);
	}

	public function getVideoData(data:VideoDataRequest, callback:(data:VideoData) -> Void):Void {
		if (!matchUri.match(data.url)) {
			callback({duration: 0});
			return;
		}
		final kind = matchUri.matched(1);
		final id = matchUri.matched(2);
		// duration comes from the server (scraped embed page): the iframe
		// api only reports duration after user interaction
		final http = new Http('/api/spotify/media?kind=$kind&id=$id');
		http.onData = text -> {
			try {
				final json = Json.parse(text);
				final duration:Float = json.duration;
				if (duration > 0) {
					callback({duration: duration, title: json.title});
					return;
				}
				callback({duration: 0});
			} catch (e) {
				callback({duration: 0});
			}
		}
		http.onError = msg -> callback({duration: 0});
		http.request();
	}

	public function loadVideo(item:VideoItem):Void {
		loadApi(() -> {
			removeVideo();
			isLoaded = false;
			isPausedState = true;
			hasStarted = false;
			lastPositionMs = 0;
			lastUpdateStamp = Timer.stamp();
			final inner = document.createDivElement();
			video = document.createDivElement();
			video.id = "videoplayer";
			video.classList.add("spotify-player");
			video.appendChild(inner);
			playerEl.appendChild(video);

			iframeApi.createController(inner, {
				uri: spotifyUri(item.url),
				width: "100%",
				height: 352,
			}, (embedController:Dynamic) -> {
				controller = embedController;
				embedController.addListener("ready", () -> {
					isLoaded = true;
					player.onCanBePlayed();
				});
				embedController.addListener("playback_update", (e:Dynamic) -> {
					final data:Dynamic = (e == null ? null : e.data) ?? {};
					final position:Null<Float> = data.position;
					final paused:Null<Bool> = data.isPaused;
					if (position != null) {
						lastPositionMs = position;
						lastUpdateStamp = Timer.stamp();
					}
					if (paused != null && paused != isPausedState) {
						isPausedState = paused;
						if (paused) {
							player.onPause();
						} else {
							hasStarted = true;
							player.onPlay();
						}
					}
				});
			});
		});
	}

	public function removeVideo():Void {
		if (video == null) return;
		isLoaded = false;
		if (controller != null) controller.destroy();
		controller = null;
		if (playerEl.contains(video)) playerEl.removeChild(video);
		video = null;
	}

	public function isVideoLoaded():Bool {
		return isLoaded;
	}

	public function play():Void {
		if (controller == null) return;
		// play() starts from the beginning, resume() continues after pause
		if (hasStarted) controller.resume();
		else controller.play();
	}

	public function pause():Void {
		if (controller == null) return;
		controller.pause();
	}

	public function isPaused():Bool {
		return isPausedState;
	}

	public function getTime():Float {
		var positionMs = lastPositionMs;
		if (!isPausedState) {
			positionMs += (Timer.stamp() - lastUpdateStamp) * 1000;
		}
		return positionMs / 1000;
	}

	public function setTime(time:Float):Void {
		if (controller == null) return;
		controller.seek(time);
		lastPositionMs = time * 1000;
		lastUpdateStamp = Timer.stamp();
	}

	public function getPlaybackRate():Float {
		return 1;
	}

	public function setPlaybackRate(rate:Float):Void {}

	public function getVolume():Float {
		return 1;
	}

	public function setVolume(volume:Float):Void {}

	public function unmute():Void {}
}

package client.players;

import Types.PlayerType;
import Types.VideoData;
import Types.VideoDataRequest;
import Types.VideoItem;

/**
	Instagram Reels / posts as plain embeds. Instagram has no playback API,
	so these are unsynced: the item plays for a fixed window per viewer and
	auto-advances. Content owned by private accounts will not render.
**/
class Instagram implements IPlayer {
	/** No playback control, so give viewers a fixed window then advance **/
	static inline var EMBED_DURATION = 90;

	final matchPost = ~/^https?:\/\/(?:www\.)?instagram\.com\/(?:[\w.]+\/)?(reel|reels|p|tv)\/([A-Za-z0-9_-]+)/;

	final main:Main;
	final player:Player;

	public function new(main:Main, player:Player) {
		this.main = main;
		this.player = player;
	}

	public function getPlayerType():PlayerType {
		return IframeType;
	}

	public function isSupportedLink(url:String):Bool {
		return matchPost.match(url);
	}

	public function getVideoData(data:VideoDataRequest, callback:(data:VideoData) -> Void):Void {
		if (!matchPost.match(data.url)) {
			callback({duration: 0});
			return;
		}
		final kind = matchPost.matched(1);
		final id = matchPost.matched(2);
		final embedKind = kind == "reels" ? "reel" : kind;
		callback({
			duration: EMBED_DURATION,
			title: kind == "p" ? "Instagram post" : "Instagram reel",
			// handled by the iframe player: instagram has no js playback api
			url: '<iframe src="https://www.instagram.com/$embedKind/$id/embed/" frameborder="0" scrolling="no" allowfullscreen allow="autoplay; encrypted-media"></iframe>',
			playerType: IframeType,
		});
	}

	// playback is done by the iframe player, these are never reached
	public function loadVideo(item:VideoItem):Void {}

	public function removeVideo():Void {}

	public function isVideoLoaded():Bool {
		return false;
	}

	public function play():Void {}

	public function pause():Void {}

	public function isPaused():Bool {
		return false;
	}

	public function getTime():Float {
		return 0;
	}

	public function setTime(time:Float):Void {}

	public function getPlaybackRate():Float {
		return 1;
	}

	public function setPlaybackRate(rate:Float):Void {}

	public function getVolume():Float {
		return 1;
	}

	public function setVolume(volume:Float) {}

	public function unmute():Void {}
}

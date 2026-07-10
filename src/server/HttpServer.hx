package server;

import Types.UploadResponse;
import haxe.crypto.Sha256;
import haxe.io.Path;
import js.node.Buffer;
import js.node.Fs.Fs;
import js.node.Http;
import js.node.Https;
import js.node.Path as JsPath;
import js.node.http.ClientRequest;
import js.node.http.IncomingMessage;
import js.node.http.ServerResponse;
import js.node.url.URL;
import json2object.ErrorUtils;
import json2object.JsonParser;
import server.cache.Cache;
import sys.FileSystem;

@:structInit
private class HttpServerConfig {
	public final dir:String;
	public final customDir:String = null;
	public final allowLocalRequests = false;
	public final cache:Cache = null;
}

typedef SetupAdminRequest = {
	name:String,
	password:String,
	passwordConfirmation:String,
}

class HttpServer {
	static final mimeTypes = [
		"html" => "text/html",
		"js" => "text/javascript",
		"css" => "text/css",
		"json" => "application/json",
		"png" => "image/png",
		"jpg" => "image/jpeg",
		"jpeg" => "image/jpeg",
		"gif" => "image/gif",
		"webp" => "image/webp",
		"avif" => "image/avif",
		"svg" => "image/svg+xml",
		"ico" => "image/x-icon",
		"wav" => "audio/wav",
		"mp3" => "audio/mpeg",
		"ogg" => "audio/ogg",
		"mp4" => "video/mp4",
		"webm" => "video/webm",
		"woff" => "application/font-woff",
		"ttf" => "application/font-ttf",
		"eot" => "application/vnd.ms-fontobject",
		"otf" => "application/font-otf",
		"wasm" => "application/wasm"
	];

	final main:Main;
	final dir:String;
	final customDir:String;
	final hasCustomRes = false;
	final allowedLocalFiles:Map<String, Bool> = [];
	final allowLocalRequests = false;
	final cache:Cache = null;
	final CHUNK_SIZE = 1024 * 1024 * 5; // 5 MB
	// temp media data while file is uploading to allow instant streaming
	final uploadingFilesSizes:Map<String, Int> = [];
	final uploadingFilesLastChunks:Map<String, Buffer> = [];

	public function new(main:Main, config:HttpServerConfig):Void {
		this.main = main;
		dir = config.dir;
		customDir = config.customDir;
		allowLocalRequests = config.allowLocalRequests;
		cache = config.cache;

		if (customDir != null) hasCustomRes = FileSystem.exists(customDir);
	}

	public function serveFiles(req:IncomingMessage, res:ServerResponse):Void {
		var url = try {
			new URL(safeDecodeURI(req.url), "http://localhost");
		} catch (e) {
			new URL("/", "http://localhost");
		}
		if (url.pathname.startsWith("/auth/twitch/")) {
			main.twitchAuth.handleRequest(req, res, url);
			return;
		}
		if (req.method == "GET" && url.pathname == "/api/emotes") {
			serveEmotes(url, res);
			return;
		}
		if (req.method == "GET" && url.pathname == "/api/twitch/media") {
			serveTwitchMedia(url, res);
			return;
		}
		if (req.method == "GET" && url.pathname == "/api/spotify/media") {
			serveSpotifyMedia(url, res);
			return;
		}
		if (req.method == "GET" && url.pathname == "/api/tiktok/media") {
			serveTikTokMedia(url, res);
			return;
		}
		if (req.method != "POST") {
			final redirect = getRoomRedirect(url.pathname);
			if (redirect != null) {
				res.redirect(redirect);
				return;
			}
			// serve the player page for room urls, the room list at /
			if (isRoomPath(url.pathname)) {
				url = new URL("/index.html", "http://localhost");
			} else if (url.pathname == "/") {
				url = new URL("/home.html", "http://localhost");
			}
		}
		var filePath = getPath(dir, url);
		final ext = Path.extension(filePath).toLowerCase();

		res.setHeader("accept-ranges", "bytes");
		res.setHeader("content-type", getMimeType(ext));

		if (req.method == "POST") {
			if (cache != null && main.config.allowFileUploads == true) {
				switch url.pathname {
					case "/upload-last-chunk":
						uploadFileLastChunk(req, res);
					case "/upload":
						uploadFile(req, res);
				}
			}
			switch url.pathname {
				case "/setup":
					finishSetup(req, res);
				case "/api/rooms":
					createRoom(req, res);
			}
			return;
		}


		if (allowLocalRequests && req.socket.remoteAddress == req.socket.localAddress
			|| allowedLocalFiles[url.pathname]) {
			if (isMediaExtension(ext)) {
				allowedLocalFiles[url.pathname] = true;
				if (serveMedia(req, res, url.pathname.urlDecode())) return;
			}
		}

		if (!isChildOf(dir, filePath)) {
			res.statusCode = 500;
			var rel = JsPath.relative(dir, filePath);
			res.end('Error getting the file: No access to $rel.');
			return;
		}

		if (url.pathname == "/setup") {
			if (main.hasAdmins()) {
				res.redirect("/");
				return;
			}

			Fs.readFile('$dir/setup.html', (err:Dynamic, data:Buffer) -> {
				data = Buffer.from(localizeHtml(data.toString(), req.headers["accept-language"]));
				res.setHeader("content-type", getMimeType("html"));
				res.end(data);
			});
			return;
		}

		if (url.pathname == "/proxy") {
			if (!proxyUrl(req, res)) res.end('Proxy error: ${req.url}');
			return;
		}

		if (hasCustomRes) {
			final path = getPath(customDir, url);
			if (Fs.existsSync(path)) filePath = path;
			final ext = Path.extension(filePath).toLowerCase();
			res.setHeader("content-type", getMimeType(ext));
		}

		if (isMediaExtension(ext)) {
			if (serveMedia(req, res, filePath)) return;
		}

		Fs.readFile(filePath, (err:Dynamic, data:Buffer) -> {
			if (err != null) {
				readFileError(err, res, filePath);
				return;
			}

			if (ext == "html") {
				if (!main.isNoState && !main.hasAdmins()) {
					res.redirect("/setup");
					return;
				}
				// replace ${textId} to localized strings
				data = cast localizeHtml(data.toString(), req.headers["accept-language"]);
			}
			res.end(data);
		});
	}

	function uploadFileLastChunk(req:IncomingMessage, res:ServerResponse) {
		var fileName = try decodeURIComponent(req.headers["content-name"]) catch (e) "";
		if (fileName.trim().length == 0) fileName = null;
		final name = cache.getFreeFileName(fileName);
		final filePath = cache.getFilePath(name);
		final body:Array<Any> = [];
		req.on("data", chunk -> body.push(chunk));
		req.on("end", () -> {
			final buffer = Buffer.concat(body);
			uploadingFilesLastChunks[filePath] = buffer;
			final json:UploadResponse = {
				info: "File last chunk uploaded",
				url: cache.getFileUrl(name)
			}
			res.status(200).json(json);
		});
	}

	function uploadFile(req:IncomingMessage, res:ServerResponse) {
		var fileName = try decodeURIComponent(req.headers["content-name"]) catch (e) "";
		if (fileName.trim().length == 0) fileName = null;
		final name = cache.getFreeFileName(fileName);
		final filePath = cache.getFilePath(name);
		final size = Std.parseInt(req.headers["content-length"]) ?? return;

		inline function end(code:Int, json:UploadResponse):Void {
			res.status(code).json(json);
			uploadingFilesSizes.remove(filePath);
			uploadingFilesLastChunks.remove(filePath);
		}

		if (size < cache.storageLimit) {
			// do not remove older cache if file is out of limit anyway
			cache.removeOlderCache(size);
		}
		if (cache.getFreeSpace() < size) {
			end(413, { // Payload Too Large
				info: cache.notEnoughSpaceErrorText,
				errorId: "freeSpace",
			});
			cache.remove(name);
			req.destroy();
			final client = main.clients.getByName(name) ?? return;
			main.serverMessage(client, cache.notEnoughSpaceErrorText);
			return;
		}

		final stream = Fs.createWriteStream(filePath);
		req.pipe(stream);

		cache.add(name);
		uploadingFilesSizes[filePath] = size;

		stream.on("close", () -> {
			end(200, {
				info: "File write stream closed.",
			});
		});
		stream.on("error", err -> {
			trace(err);
			end(500, {
				info: "File write stream error.",
			});
			cache.remove(name);
		});
		req.on("error", err -> {
			trace("Request Error:", err);
			stream.destroy();
			end(500, {
				info: "File request error.",
			});
			cache.remove(name);
		});
	}

	function finishSetup(req:IncomingMessage, res:ServerResponse) {
		if (main.hasAdmins()) {
			return res.redirect("/");
		}

		final bodyChunks:Array<Buffer> = [];

		req.on("data", chunk -> {
			bodyChunks.push(chunk);
		});

		req.on("end", () -> {
			final body = Buffer.concat(bodyChunks).toString();
			final jsonParser = new JsonParser<SetupAdminRequest>();
			final jsonData = jsonParser.fromJson(body);
			if (jsonParser.errors.length > 0) {
				final errors = ErrorUtils.convertErrorArray(jsonParser.errors);
				trace(errors);
				res.status(400).json({success: false, errors: []});
				return;
			}
			final name = jsonData.name;
			final password = jsonData.password;
			final passwordConfirmation = jsonData.passwordConfirmation;
			final lang = req.headers["accept-language"] ?? "en";
			final errors:Array<{type:String, error:String}> = [];

			if (main.isBadClientName(name)) {
				final error = Lang.get(lang, "usernameError")
					.replace("$MAX", '${main.config.maxLoginLength}');
				errors.push({
					type: "name",
					error: error
				});
			}

			final min = Main.MIN_PASSWORD_LENGTH;
			final max = Main.MAX_PASSWORD_LENGTH;
			if (password.length < min || password.length > max) {
				final error = Lang.get(lang, "passwordError")
					.replace("$MIN", '$min').replace("$MAX", '$max');
				errors.push({
					type: "password",
					error: error
				});
			}

			if (password != passwordConfirmation) {
				errors.push({
					type: "password",
					error: Lang.get(lang, "passwordsMismatchError")
				});
			}

			if (errors.length > 0) {
				res.status(400).json({success: false, errors: errors});
				return;
			}

			main.addAdmin(name, password);
			res.status(200).json({success: true});
		});
	}

	function getRoomRedirect(pathname:String):Null<String> {
		// strip trailing slash so relative asset paths keep resolving from "/"
		if (pathname.length > 1 && pathname.endsWith("/")) {
			final stripped = pathname.substr(0, pathname.length - 1);
			if (isRoomPath(stripped)) return stripped;
		}
		return null;
	}

	/** Emote names + urls of a room, used by client chat completion. **/
	function serveEmotes(url:URL, res:ServerResponse):Void {
		final slug = (url.searchParams.get("room") ?? "").toLowerCase();
		final room = main.rooms.resolve(slug);
		if (room == null) {
			res.status(404).json({error: "No such room."});
			return;
		}
		final emotes:Array<{name:String, url:String}> = [];
		final twitchChat = room.twitchChat;
		if (twitchChat != null) {
			for (emote in twitchChat.getEmoteList()) {
				emotes.push({name: emote.name, url: emote.url});
			}
		} else {
			for (emote in main.config.emotes) {
				emotes.push({name: emote.name, url: emote.image});
			}
		}
		res.status(200).json({emotes: emotes});
	}

	/** Title + duration for twitch vods/clips/streams (player metadata). **/
	function serveTwitchMedia(url:URL, res:ServerResponse):Void {
		inline function respond(info:Null<{title:String, ?duration:Float}>):Void {
			if (info == null) res.status(404).json({error: "Not found."});
			else res.status(200).json(info);
		}
		final vodId = url.searchParams.get("video");
		if (vodId != null) {
			server.twitch.TwitchApi.getVodInfo(vodId).then(info -> respond(info));
			return;
		}
		final clipId = url.searchParams.get("clip");
		if (clipId != null) {
			server.twitch.TwitchApi.getClipInfo(clipId).then(info -> respond(info));
			return;
		}
		final channel = url.searchParams.get("channel");
		if (channel != null) {
			server.twitch.TwitchApi.getStreamInfo(channel).then(info -> respond(info));
			return;
		}
		res.status(400).json({error: "Pass video, clip or channel."});
	}

	/**
		Proxies the tiktok oembed lookup: browsers with tracking protection
		(firefox etp, ad blockers) block client-side requests to tiktok.com,
		so the title has to be fetched server-side.
	**/
	function serveTikTokMedia(url:URL, res:ServerResponse):Void {
		final target = url.searchParams.get("url") ?? "";
		final host = try {
			new URL(target).hostname;
		} catch (e) {
			"";
		}
		// not an open proxy: tiktok urls only
		if (host != "tiktok.com" && !host.endsWith(".tiktok.com")) {
			res.status(400).json({error: "Pass a tiktok video url."});
			return;
		}
		final oembedUrl = 'https://www.tiktok.com/oembed?url=${target.urlEncode()}';
		server.twitch.TwitchApi.fetchJson(oembedUrl).then(json -> {
			res.status(200).json({
				title: (json.title : Null<String>),
				authorName: (json.author_name : Null<String>),
			});
		}).catchError(err -> {
			trace('TikTok oembed failed for $target: $err');
			res.status(502).json({error: "TikTok lookup failed."});
		});
	}

	final matchSpotifyId = ~/^[A-Za-z0-9]{10,30}$/;
	final matchSpotifyDuration = ~/"duration":(\d+)/;
	final matchSpotifyName = ~/"name":"((?:[^"\\]|\\.)*)"/;

	/**
		Title + duration for spotify tracks/episodes, scraped from the public
		embed page (the oembed api has no duration and the iframe api only
		reports it after user interaction).
	**/
	function serveSpotifyMedia(url:URL, res:ServerResponse):Void {
		final kind = url.searchParams.get("kind") ?? "track";
		final id = url.searchParams.get("id") ?? "";
		if ((kind != "track" && kind != "episode") || !matchSpotifyId.match(id)) {
			res.status(400).json({error: "Pass kind=track|episode and id."});
			return;
		}
		final pageUrl = 'https://open.spotify.com/embed/$kind/$id';
		final options:Dynamic = {headers: {"User-Agent": "Mozilla/5.0"}};
		final request:js.lib.Promise<String> = js.Syntax.code(
			"fetch({0}, {1}).then(r => { if (!r.ok) throw new Error('HTTP ' + r.status); return r.text(); })",
			pageUrl, options
		);
		request.then(html -> {
			if (!matchSpotifyDuration.match(html)) {
				res.status(404).json({error: "No duration found."});
				return;
			}
			final durationMs = Std.parseFloat(matchSpotifyDuration.matched(1));
			final names:Array<String> = [];
			var rest = html;
			while (names.length < 2 && matchSpotifyName.match(rest)) {
				// unescape json string escapes by parsing it back as json
				try {
					names.push(haxe.Json.parse('"${matchSpotifyName.matched(1)}"'));
				} catch (e) {}
				rest = matchSpotifyName.matchedRight();
			}
			final title = switch names.length {
				case 0: "Spotify";
				case 1: names[0];
				case _: '${names[1]} — ${names[0]}';
			}
			res.status(200).json({
				title: title,
				duration: durationMs / 1000,
			});
		}).catchError(err -> {
			trace('Spotify embed scrape failed for $kind/$id: $err');
			res.status(502).json({error: "Spotify lookup failed."});
		});
	}

	final roomCreationTimes:Map<String, Array<Float>> = [];

	function createRoom(req:IncomingMessage, res:ServerResponse):Void {
		final bodyChunks:Array<Buffer> = [];
		req.on("data", chunk -> bodyChunks.push(chunk));
		req.on("end", () -> {
			inline function fail(error:String):Void {
				res.status(400).json({error: error});
			}
			final body:Dynamic = try {
				haxe.Json.parse(Buffer.concat(bodyChunks).toString());
			} catch (e) {
				fail("Invalid request body.");
				return;
			}
			final name:Null<String> = body.name;
			if (name == null || name.trim().length == 0 || name.length > 40) {
				fail("Room name should be 1-40 characters.");
				return;
			}
			final slug = RoomManager.slugify(name);
			if (!RoomManager.isValidSlug(slug)) {
				fail("Room name should form a valid url slug (3-32 letters, digits, - or _).");
				return;
			}
			if (main.rooms.exists(slug)) {
				fail("This room already exists.");
				return;
			}
			final password:Null<String> = body.password;
			if (password != null && password.length > Main.MAX_PASSWORD_LENGTH) {
				fail("Password is too long.");
				return;
			}

			// per-ip rate limit: 5 rooms per 10 minutes
			final ip = main.clientIp(req);
			final now = Date.now().getTime();
			final times = (roomCreationTimes[ip] ?? []).filter(t -> now - t < 10 * 60 * 1000);
			if (times.length >= 5) {
				res.status(429).json({error: "Too many rooms created, try again later."});
				return;
			}
			times.push(now);
			roomCreationTimes[ip] = times;

			final hasPassword = password != null && password.length > 0;
			main.rooms.createDynamicRoom({
				slug: slug,
				type: "private",
				name: name.trim(),
				isUnlisted: true,
				passwordHash: hasPassword ? Sha256.encode(password + main.config.salt) : null,
			});
			trace('Room $slug created by $ip');
			res.status(200).json({slug: slug});
		});
	}

	function isRoomPath(pathname:String):Bool {
		if (!pathname.startsWith("/")) return false;
		final slug = pathname.substr(1).toLowerCase();
		if (slug.contains("/")) return false;
		// optimistic: any valid slug serves the player page, since unknown
		// slugs may resolve to a twitch channel room on ws connect
		return RoomManager.isValidSlug(slug);
	}

	function getPath(dir:String, url:URL):String {
		final filePath = dir.urlDecode() + decodeURIComponent(url.pathname);
		if (!FileSystem.isDirectory(filePath)) return filePath;
		return Path.addTrailingSlash(filePath) + "index.html";
	}

	function readFileError(err:Dynamic, res:ServerResponse, filePath:String):Void {
		res.setHeader("content-type", getMimeType("html"));
		if (err.code == "ENOENT") {
			res.statusCode = 404;
			var rel = JsPath.relative(dir, filePath);
			res.end('File $rel not found.');
		} else {
			res.statusCode = 500;
			res.end('Error getting the file: $err.');
		}
	}

	function serveMedia(req:IncomingMessage, res:ServerResponse, filePath:String):Bool {
		if (!Fs.existsSync(filePath)) return false;
		var videoSize:Int = cast Fs.statSync(filePath).size;
		// use future content length to start playing it before uploaded
		if (uploadingFilesSizes.exists(filePath)) {
			videoSize = uploadingFilesSizes[filePath];
		}
		final rangeHeader:String = req.headers["range"];
		if (rangeHeader == null) {
			res.statusCode = 200;
			res.setHeader("content-length", '$videoSize');
			final videoStream = Fs.createReadStream(filePath);
			videoStream.pipe(res);
			res.on("error", () -> videoStream.destroy());
			res.on("close", () -> videoStream.destroy());
			return true;
		}
		final range = parseRangeHeader(rangeHeader, videoSize);
		final start = range.start;
		final end = range.end;
		final contentLength = end - start + 1;

		res.setHeader("content-range", 'bytes $start-$end/$videoSize');
		res.setHeader("content-length", '$contentLength');
		res.statusCode = 206; // partial content

		// check for last chunk cache for instant play while uploading
		final buffer = uploadingFilesLastChunks[filePath];
		if (buffer != null && end == videoSize - 1 && contentLength < buffer.byteLength) {
			final bufferStart = (buffer.byteLength - contentLength).limitMin(0);
			res.end(buffer.slice(bufferStart));
			return true;
		}

		// stream the video chunk to the client
		final videoStream = Fs.createReadStream(
			filePath,
			{start: start, end: end}
		);
		videoStream.pipe(res);
		res.on("error", () -> videoStream.destroy());
		res.on("close", () -> videoStream.destroy());
		return true;
	}

	function parseRangeHeader(rangeHeader:String, videoSize:Int):{start:Int, end:Int} {
		final ranges = ~/[-=]/g.split(rangeHeader);
		var start = Std.parseInt(ranges[1]);
		if (Utils.isOutOfRange(start, 0, videoSize - 1)) start = 0;
		var end = Std.parseInt(ranges[2]);
		if (end == null) end = start + CHUNK_SIZE;
		if (Utils.isOutOfRange(end, start, videoSize - 1)) end = (videoSize - 1).limitMin(0);
		return {
			start: start,
			end: end
		};
	}

	function isMediaExtension(ext:String):Bool {
		return switch ext {
			case "mp4", "webm", "mp3", "ogg", "wav": true;
			case _: false;
		}
	}

	final matchLang = ~/^[A-z]+/;
	final matchVarString = ~/\${([A-z_]+)}/g;

	function localizeHtml(data:String, lang:String):String {
		if (!data.contains("<!-- localization-template -->")) return data;
		if (lang != null && matchLang.match(lang)) {
			lang = matchLang.matched(0);
		} else lang = "en";
		data = matchVarString.map(data, (regExp) -> {
			final key = regExp.matched(1);
			return Lang.get(lang, key);
		});
		return data;
	}

	function proxyUrl(req:IncomingMessage, res:ServerResponse):Bool {
		final url = req.url.replace("/proxy?url=", "");
		final proxy = proxyRequest(url, req, res, proxyRes -> {
			final redirectUrl = proxyRes.headers["location"] ?? return false;
			final proxy2 = proxyRequest(redirectUrl, req, res, proxyRes -> false);
			if (proxy2 == null) {
				if (!res.headersSent) {
					res.end('Proxy error: multiple redirects for url $redirectUrl');
				}
				return true;
			}
			req.pipe(proxy2);
			req.on("error", () -> proxy2.destroy());
			return true;
		});
		if (proxy == null) return false;
		req.pipe(proxy);
		req.on("error", () -> proxy.destroy());
		return true;
	}

	function proxyRequest(
		url:String,
		req:IncomingMessage,
		res:ServerResponse,
		cancelProxyRequest:(proxyRes:IncomingMessage) -> Bool
	):Null<ClientRequest> {
		final url = try {
			new URL(safeDecodeURI(url));
		} catch (e) {
			return null;
		}
		if (url.host == req.headers["host"]) return null;
		final options = {
			host: url.hostname,
			port: Std.parseInt(url.port),
			path: url.pathname + url.search,
			method: req.method
		};
		req.headers["referer"] = url.toString();
		req.headers["host"] = url.hostname;

		final request = url.protocol == "https:" ? Https.request : Http.request;
		final proxy = request(options, proxyRes -> {
			if (cancelProxyRequest(proxyRes)) {
				proxyRes.destroy();
				return;
			}
			proxyRes.headers["content-type"] = "application/octet-stream";
			res.writeHead(proxyRes.statusCode, proxyRes.headers);
			proxyRes.pipe(res);

			// clean up when response ends
			proxyRes.on("end", () -> {
				if (!res.writableEnded) res.end();
			});
		});

		proxy.on("error", err -> {
			proxy.destroy();
			if (!res.headersSent) {
				res.end('Proxy error: ${url.href}');
			}
		});
		// clean up when client disconnects (seeking/abort)
		res.on("close", () -> {
			if (!proxy.destroyed) proxy.destroy();
		});

		return proxy;
	}

	function isChildOf(parent:String, child:String):Bool {
		final rel = JsPath.relative(parent, child);
		return rel.length > 0 && !rel.startsWith("..") && !JsPath.isAbsolute(rel);
	}

	function getMimeType(ext:String):String {
		return mimeTypes[ext] ?? "application/octet-stream";
	}

	final ctrlCharacters = ~/[\u0000-\u001F\u007F-\u009F\u2000-\u200D\uFEFF]/g;

	function safeDecodeURI(data:String):String {
		try {
			data = decodeURI(data);
		} catch (err) {
			data = "";
		}
		data = ctrlCharacters.replace(data, "");
		return data;
	}

	inline function decodeURI(data:String):String {
		return js.Syntax.code("decodeURI({0})", data);
	}

	inline function decodeURIComponent(data:String):String {
		return js.Syntax.code("decodeURIComponent({0})", data);
	}
}

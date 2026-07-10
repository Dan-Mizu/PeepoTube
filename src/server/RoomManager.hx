package server;

import Types.RoomConfigEntry;
import haxe.Json;
import haxe.Timer;
import server.twitch.TwitchApi;
import sys.FileSystem;
import sys.io.File;

class RoomManager {
	/** Dynamic room is removed from memory after being empty for this long **/
	static inline var EMPTY_ROOM_GC_DELAY = 10 * 60 * 1000;
	static inline var GC_CHECK_INTERVAL = 60 * 1000;

	public static final matchSlug = ~/^[a-z0-9_-]{3,32}$/;
	public static final reservedSlugs = [
		"css", "js", "img", "langs", "plugins", "proxy", "setup",
		"upload", "upload-last-chunk", "auth", "api", "home",
		"favicon.ico", "manifest.json", "client.js",
	];

	final main:Main;

	public final rooms:Map<String, Room> = [];
	public var defaultRoom(default, null):Room;

	public function new(main:Main) {
		this.main = main;
	}

	public function init():Void {
		final entries = main.config.rooms ?? [];
		if (entries.length == 0) {
			entries.push({
				slug: "main",
				type: "private",
				permanent: true,
			});
		}
		for (i => entry in entries) {
			if (!isValidSlug(entry.slug)) {
				trace('Warning: skipping configured room with invalid slug "${entry.slug}"');
				continue;
			}
			entry.permanent = true;
			final room = new Room(main, entry, defaultRoom == null);
			if (defaultRoom == null) {
				defaultRoom = room;
				migrateLegacyState(room);
			}
			room.loadState();
			rooms[entry.slug] = room;
		}
		if (defaultRoom == null) throw "No valid rooms configured";

		new Timer(GC_CHECK_INTERVAL).run = collectEmptyRooms;
	}

	/** Moves pre-multiroom `user/state.json` into the default room's folder. **/
	function migrateLegacyState(room:Room):Void {
		if (main.isNoState) return;
		final legacyPath = '${main.userDir}/state.json';
		final newPath = '${room.roomDir}/state.json';
		if (!FileSystem.exists(legacyPath)) return;
		if (FileSystem.exists(newPath)) return;
		trace('Migrating legacy state.json to room ${room.slug}...');
		Utils.ensureDir(room.roomDir);
		FileSystem.rename(legacyPath, newPath);
	}

	public static function isValidSlug(slug:String):Bool {
		if (!matchSlug.match(slug)) return false;
		if (reservedSlugs.contains(slug)) return false;
		return true;
	}

	function dynamicRoomConfigPath(slug:String):String {
		return '${main.roomsDir}/$slug/room.json';
	}

	/** True if `slug` maps to an active or resolvable-from-disk room. **/
	public function exists(slug:String):Bool {
		if (!isValidSlug(slug)) return false;
		if (rooms.exists(slug)) return true;
		if (main.isNoState) return false;
		return FileSystem.exists(dynamicRoomConfigPath(slug));
	}

	/** Returns the active room for `slug`, reviving a dormant dynamic room if needed. **/
	public function resolve(slug:String):Null<Room> {
		final room = rooms[slug];
		if (room != null) return room;
		if (!isValidSlug(slug)) return null;
		if (main.isNoState) return null;
		final configPath = dynamicRoomConfigPath(slug);
		if (!FileSystem.exists(configPath)) return null;
		final entry:RoomConfigEntry = try {
			Json.parse(File.getContent(configPath));
		} catch (e) {
			trace('Failed to parse $configPath: $e');
			return null;
		}
		entry.slug = slug;
		entry.permanent = false;
		final revived = new Room(main, entry);
		revived.loadState();
		rooms[slug] = revived;
		trace('Room $slug revived from disk');
		return revived;
	}

	public function addRoom(room:Room):Void {
		rooms[room.slug] = room;
	}

	/** Creates and registers a user-made room, persisting its config to disk. **/
	public function createDynamicRoom(entry:RoomConfigEntry):Room {
		entry.permanent = false;
		final room = new Room(main, entry);
		rooms[entry.slug] = room;
		saveDynamicRoomConfig(room);
		return room;
	}

	static inline var FAILED_LOOKUP_TTL = 60 * 1000;

	final pendingTwitchLookups:Map<String, Array<(room:Null<Room>) -> Void>> = [];
	final failedTwitchLookups:Map<String, Float> = [];

	/**
		Resolves `slug` as a room, auto-creating a twitch room when the slug
		matches an existing Twitch channel (`/<channel>` urls just work).
	**/
	public function resolveTwitchChannelRoom(slug:String, callback:(room:Null<Room>) -> Void):Void {
		final existing = resolve(slug);
		if (existing != null) {
			callback(existing);
			return;
		}
		if (!isValidSlug(slug) || !TwitchApi.isConfigured || main.isNoState) {
			callback(null);
			return;
		}
		final failedAt = failedTwitchLookups[slug];
		if (failedAt != null && Date.now().getTime() - failedAt < FAILED_LOOKUP_TTL) {
			callback(null);
			return;
		}
		// dedupe concurrent lookups for the same slug
		final pending = pendingTwitchLookups[slug];
		if (pending != null) {
			pending.push(callback);
			return;
		}
		pendingTwitchLookups[slug] = [callback];
		TwitchApi.getUserByLogin(slug).then(user -> {
			final callbacks = pendingTwitchLookups[slug] ?? [];
			pendingTwitchLookups.remove(slug);
			if (user == null) {
				failedTwitchLookups[slug] = Date.now().getTime();
				for (cb in callbacks) cb(null);
				return;
			}
			final room = rooms[slug] ?? {
				trace('Auto-creating twitch room for #${user.login}');
				createDynamicRoom({
					slug: slug,
					type: "twitch",
					name: user.displayName,
					twitchChannel: user.login,
					isUnlisted: true,
				});
			}
			for (cb in callbacks) cb(room);
		});
	}

	public static function slugify(name:String):String {
		var slug = name.toLowerCase().trim();
		slug = ~/[^a-z0-9_-]+/g.replace(slug, "-");
		slug = ~/-+/g.replace(slug, "-");
		slug = ~/^-|-$/g.replace(slug, "");
		return slug;
	}

	public function saveDynamicRoomConfig(room:Room):Void {
		if (main.isNoState) return;
		Utils.ensureDir(room.roomDir);
		File.saveContent(
			dynamicRoomConfigPath(room.slug),
			Json.stringify(room.entry, "\t")
		);
	}

	function collectEmptyRooms():Void {
		final now = Date.now().getTime();
		for (slug => room in rooms) {
			if (room.isPermanent) continue;
			if (room.clients.length > 0) continue;
			if (room.emptySince == 0) continue;
			if (now - room.emptySince < EMPTY_ROOM_GC_DELAY) continue;
			trace('Room $slug is empty, unloading');
			room.dispose();
			rooms.remove(slug);
		}
	}

	public function saveAll():Void {
		for (room in rooms) {
			room.saveState();
			room.logger.saveLog();
		}
	}
}

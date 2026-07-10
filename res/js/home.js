(() => {
	const roomList = document.getElementById("room-list");
	const form = document.getElementById("create-form");
	const typePrivate = document.getElementById("type-private");
	const typeTwitch = document.getElementById("type-twitch");
	const channelLabel = document.getElementById("twitch-channel-label");
	const channelInput = document.getElementById("twitch-channel");
	const errorEl = document.getElementById("form-error");
	let roomType = "private";

	function setType(type) {
		roomType = type;
		typePrivate.classList.toggle("active", type === "private");
		typeTwitch.classList.toggle("active", type === "twitch");
		channelLabel.classList.toggle("hidden", type !== "twitch");
	}
	typePrivate.onclick = () => setType("private");
	typeTwitch.onclick = () => setType("twitch");

	async function loadRooms() {
		try {
			const res = await fetch("/api/rooms");
			const data = await res.json();
			renderRooms(data.rooms || []);
		} catch (e) {
			roomList.innerHTML = '<div class="empty">Failed to load rooms.</div>';
		}
	}

	function renderRooms(rooms) {
		roomList.textContent = "";
		if (rooms.length === 0) {
			const empty = document.createElement("div");
			empty.className = "empty";
			empty.textContent = "No rooms yet — create the first one below.";
			roomList.appendChild(empty);
			return;
		}
		for (const room of rooms) {
			const card = document.createElement("a");
			card.className = "room-card";
			card.href = "/" + room.slug;

			const name = document.createElement("span");
			name.className = "room-name";
			name.textContent = room.name;
			card.appendChild(name);

			if (room.hasPassword) {
				const lock = document.createElement("span");
				lock.className = "room-tag";
				lock.textContent = "🔒";
				card.appendChild(lock);
			}

			const tag = document.createElement("span");
			tag.className = "room-tag" + (room.type === "twitch" ? " twitch" : "");
			tag.textContent = room.type === "twitch" ? "#" + room.twitchChannel : "private";
			card.appendChild(tag);

			const viewers = document.createElement("span");
			viewers.className = "room-viewers";
			viewers.textContent = room.viewers + (room.viewers === 1 ? " viewer" : " viewers");
			card.appendChild(viewers);

			roomList.appendChild(card);
		}
	}

	form.onsubmit = async e => {
		e.preventDefault();
		errorEl.textContent = "";
		const body = {
			name: document.getElementById("room-name").value.trim(),
			type: roomType,
			twitchChannel: channelInput.value.trim() || null,
			password: document.getElementById("room-password").value || null,
			isUnlisted: document.getElementById("room-unlisted").checked
		};
		try {
			const res = await fetch("/api/rooms", {
				method: "POST",
				headers: {"Content-Type": "application/json"},
				body: JSON.stringify(body)
			});
			const data = await res.json();
			if (!res.ok) {
				errorEl.textContent = data.error || "Failed to create the room.";
				return;
			}
			window.location.href = "/" + data.slug;
		} catch (err) {
			errorEl.textContent = "Failed to create the room.";
		}
	};

	loadRooms();
	setInterval(loadRooms, 15000);
})();

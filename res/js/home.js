(() => {
	const channelForm = document.getElementById("channel-form");
	channelForm.onsubmit = e => {
		e.preventDefault();
		const channel = document.getElementById("channel-name").value.trim()
			.toLowerCase().replace(/^#/, "");
		if (!channel) return;
		window.location.href = "/" + channel;
	};

	const form = document.getElementById("create-form");
	const errorEl = document.getElementById("form-error");
	form.onsubmit = async e => {
		e.preventDefault();
		errorEl.textContent = "";
		const body = {
			name: document.getElementById("room-name").value.trim(),
			password: document.getElementById("room-password").value || null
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
})();

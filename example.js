const {
	checkPermissions,
	getFocusedElementInfo,
	AccessibilityObserver,
} = require("./index");

const child_process = require("node:child_process");
const assert = require("node:assert");
const { attach, findNvim } = require("neovim");

const nvim = attach({ socket: "/tmp/nvim.sock" });

async function main() {
	console.log("Checking accessibility permissions...");

	if (!checkPermissions()) {
		console.error("❌ Accessibility permissions not granted.");
		console.error(
			"   Please enable in: System Settings > Privacy & Security > Accessibility",
		);
		process.exit(1);
	}

	console.log("✅ Accessibility permissions granted\n");

	// Get the current focused element
	const current = getFocusedElementInfo();
	if (current) {
		// console.log(current, "\n");

		const buf = await nvim.buffer;
		await buf.setLines(current.text?.split("\n") ?? [], { start: 0, end: -1 });
	}

	// Create an observer for real-time focus changes
	const observer = new AccessibilityObserver();

	// Listen for focus change events
	observer.on("focusChanged", async (info) => {
		// console.log(info, "\n");
		if (info.text !== null) {
			const buf = await nvim.buffer;
			await buf.setLines(info.text?.split("\n") ?? [], { start: 0, end: -1 });
		}
	});

	observer.on("error", (err) => {
		console.error("Error:", err.message);
	});

	observer.on("started", () => {
		console.log("👀 Started observing focus and text changes...");
		console.log("   Switch between apps and UI elements to see focus events.");
		console.log("   Type in a text field to see text change events.");
		console.log("   Press Ctrl+C to exit.\n");
	});

	observer.on("stopped", () => {
		console.log("🛑 Stopped observing");
	});

	// Start observing
	try {
		await observer.start();
	} catch (err) {
		console.error("Failed to start observer:", err.message);
		process.exit(1);
	}

	// Graceful shutdown
	process.on("SIGINT", () => {
		console.log("\n");
		observer.stop();
		process.exit(0);
	});

	process.on("SIGTERM", () => {
		observer.stop();
		process.exit(0);
	});

	// const found = findNvim({ orderBy: "desc", minVersion: "0.9.0" });
	// console.log(found);
	// const nvim_proc = child_process.spawn(
	// 	found.matches[0].path,
	// 	["--clean", "--embed"],
	// 	{},
	// );
	// const nvim = attach({ proc: nvim_proc });

	// const nvim = attach({ socket: "/tmp/nvim.sock" });

	// const buf = await nvim.buffer;
	// await buf.append(["line1", "line2"]);

	// if (nvim_proc.disconnect) {
	// 	nvim_proc.disconnect();
	// }

	// nvim.quit();

	// while (nvim_proc.exitCode === null) {
	// 	await new Promise((resolve) => setTimeout(resolve, 100));
	// 	console.log("waiting for Nvim (pid %d) to exit", nvim_proc.pid);
	// }
	// console.log("Nvim exit code: %d", nvim_proc.exitCode);
}

main().catch(console.error);

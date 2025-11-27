const koffi = require("koffi");
const { EventEmitter } = require("events");
const fs = require("fs");
const net = require("net");
const path = require("path");

// Load the dynamic library
const libPath = path.join(__dirname, "libaccessibility.dylib");
let lib;

try {
	lib = koffi.load(libPath);
} catch (e) {
	throw new Error(
		`Failed to load libaccessibility.dylib. Make sure to compile it first:\n` +
			`  swiftc -emit-library -o libaccessibility.dylib accessibility-lib.swift -framework AppKit -framework ApplicationServices\n\n` +
			`Original error: ${e.message}`,
	);
}

// Define C function signatures
const accessibility_check_permissions = lib.func(
	"int accessibility_check_permissions()",
);
const accessibility_get_focused_element_info = lib.func(
	"void* accessibility_get_focused_element_info()",
);
const accessibility_free_string = lib.func(
	"void accessibility_free_string(void*)",
);
const accessibility_set_event_fd = lib.func(
	"void accessibility_set_event_fd(int)",
);
const accessibility_get_next_event = lib.func(
	"void* accessibility_get_next_event()",
);
const accessibility_start_observing_threaded = lib.func(
	"int accessibility_start_observing_threaded()",
);
const accessibility_stop_observing_threaded = lib.func(
	"int accessibility_stop_observing_threaded()",
);

/**
 * Reads a C string from a pointer and frees it
 * @param {*} ptr - Pointer to C string
 * @returns {string|null} - The string or null
 */
function readAndFreeString(ptr) {
	if (!ptr) return null;

	const str = koffi.decode(ptr, "char", -1);
	accessibility_free_string(ptr);
	return str;
}

/**
 * Check if accessibility permissions are granted
 * @returns {boolean}
 */
function checkPermissions() {
	return accessibility_check_permissions() === 1;
}

/**
 * Get information about the currently focused element
 * @returns {object|null} - Object with role and roleDescription, or null
 */
function getFocusedElementInfo() {
	const ptr = accessibility_get_focused_element_info();
	const str = readAndFreeString(ptr);

	if (!str) return null;

	try {
		return JSON.parse(str);
	} catch {
		return null;
	}
}

/**
 * AccessibilityObserver - EventEmitter that emits focus change events in real-time
 *
 * Uses a pipe to receive notifications from the Swift library's background thread,
 * integrating directly with Node.js's event loop for true async behavior.
 */
class AccessibilityObserver extends EventEmitter {
	constructor() {
		super();
		this._isObserving = false;
		this._readStream = null;
		this._pipeFds = null;
	}

	/**
	 * Start observing focus changes
	 * Events are emitted as 'focusChanged' with the element info
	 * @returns {Promise<boolean>} - Resolves to true if started successfully
	 */
	async start() {
		if (this._isObserving) {
			return true;
		}

		if (!checkPermissions()) {
			const err = new Error(
				"Accessibility permissions not granted. Please enable in System Settings > Privacy & Security > Accessibility",
			);
			this.emit("error", err);
			throw err;
		}

		// Create a pipe using the pipe() syscall
		// pipe[0] = read end, pipe[1] = write end
		const { pipe } = await import("node:child_process").then((m) => m);

		// We need to create a pipe using native bindings
		// Since koffi can call C functions, let's use it to create a pipe
		const libc = koffi.load("libc.dylib");
		const c_pipe = libc.func("int pipe(int*)");

		const pipeFds = new Int32Array(2);
		const result = c_pipe(pipeFds);

		if (result !== 0) {
			throw new Error("Failed to create pipe");
		}

		this._pipeFds = pipeFds;
		const readFd = pipeFds[0];
		const writeFd = pipeFds[1];

		// Tell the Swift library to write to our pipe
		accessibility_set_event_fd(writeFd);

		// Create a readable stream from the read end of the pipe
		// This integrates directly with Node's event loop!
		this._readStream = fs.createReadStream(null, {
			fd: readFd,
			autoClose: true,
			highWaterMark: 64, // Small buffer for low latency
		});

		this._readStream.on("data", () => {
			// Each byte in the chunk represents one event notification
			// Drain all pending events
			this._drainEvents();
		});

		this._readStream.on("error", (err) => {
			// EAGAIN is normal for non-blocking reads
			if (err.code !== "EAGAIN") {
				this.emit("error", err);
			}
		});

		this._readStream.on("close", () => {
			if (this._isObserving) {
				this.emit("error", new Error("Pipe closed unexpectedly"));
				this.stop();
			}
		});

		// Start the threaded observer
		const startResult = accessibility_start_observing_threaded();
		if (startResult !== 1) {
			this._cleanup();
			throw new Error("Failed to start accessibility observer");
		}

		this._isObserving = true;
		this.emit("started");

		return true;
	}

	/**
	 * Drain all pending events from the queue
	 * @private
	 */
	_drainEvents() {
		let ptr;
		while (true) {
			ptr = accessibility_get_next_event();
			if (ptr === null) break;
			const str = readAndFreeString(ptr);
			if (str) {
				try {
					const data = JSON.parse(str);
					this.emit("focusChanged", data);
				} catch (e) {
					this.emit("error", new Error(`Failed to parse event: ${e.message}`));
				}
			}
		}
	}

	/**
	 * Cleanup resources
	 * @private
	 */
	_cleanup() {
		if (this._readStream) {
			this._readStream.destroy();
			this._readStream = null;
		}

		if (this._pipeFds) {
			// Close write end if still open
			try {
				fs.closeSync(this._pipeFds[1]);
			} catch {
				// Ignore
			}
			this._pipeFds = null;
		}
	}

	/**
	 * Stop observing focus changes
	 */
	stop() {
		if (!this._isObserving) return;

		this._isObserving = false;
		accessibility_stop_observing_threaded();
		this._cleanup();

		this.emit("stopped");
	}

	/**
	 * Check if currently observing
	 * @returns {boolean}
	 */
	get isObserving() {
		return this._isObserving;
	}
}

module.exports = {
	checkPermissions,
	getFocusedElementInfo,
	AccessibilityObserver,
};

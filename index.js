const koffi = require("koffi");
const { EventEmitter } = require("node:events");
const fs = require("node:fs");
const path = require("node:path");
const { attach } = require("neovim");

// Logging utility that writes to log.txt with timestamps
const logFilePath = path.join(__dirname, "log.txt");

function log(...args) {
	const timestamp = new Date().toISOString();
	const message = args
		.map((arg) =>
			typeof arg === "object" ? JSON.stringify(arg, null, 2) : String(arg),
		)
		.join(" ");
	const logLine = `[${timestamp}] ${message}\n`;
	fs.appendFileSync(logFilePath, logLine);
}

log.error = (...args) => {
	const timestamp = new Date().toISOString();
	const message = args
		.map((arg) =>
			typeof arg === "object" ? JSON.stringify(arg, null, 2) : String(arg),
		)
		.join(" ");
	const logLine = `[${timestamp}] ERROR: ${message}\n`;
	fs.appendFileSync(logFilePath, logLine);
};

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
const accessibility_start_keyboard_capture = lib.func(
	"int accessibility_start_keyboard_capture()",
);
const accessibility_stop_keyboard_capture = lib.func(
	"int accessibility_stop_keyboard_capture()",
);
const accessibility_set_focused_element_text = lib.func(
	"int accessibility_set_focused_element_text(const char*)",
);
const accessibility_set_focused_element_selected_text_range = lib.func(
	"int accessibility_set_focused_element_selected_text_range(int, int)",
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

const SET_TEXT_ERRORS = {
	"-1": "Text parameter is null",
	"-2": "No focused element found",
	"-3": "Element is not text-editable",
	"-4": "Value attribute is not settable",
};

/**
 * Set the text value of the currently focused text input element
 * @param {string} text - The text to set
 * @returns {boolean} - true if the text was set successfully, false otherwise
 */
function setFocusedElementText(text) {
	if (typeof text !== "string") {
		return false;
	}
	const result = accessibility_set_focused_element_text(text);
	if (result === 1) {
		return true;
	}
	const errorMsg = SET_TEXT_ERRORS[String(result)];
	if (errorMsg) {
		log.error(`setFocusedElementText failed: ${errorMsg}`);
	} else if (result <= -100) {
		log.error(`setFocusedElementText failed: AXError code ${-(result + 100)}`);
	} else {
		log.error(`setFocusedElementText failed: Unknown error ${result}`);
	}
	return false;
}

/**
 * Set the selected text range (cursor position) of the currently focused text input element
 * @param {number} location - Character offset from start of text
 * @param {number} length - Length of selection (0 for just cursor position)
 * @returns {boolean} - true if set successfully, false otherwise
 */
function setFocusedElementSelectedTextRange(location, length = 0) {
	const result = accessibility_set_focused_element_selected_text_range(
		location,
		length,
	);
	if (result === 1) {
		return true;
	}
	log.error(`setFocusedElementSelectedTextRange failed: error code ${result}`);
	return false;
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
		this._keyboardCaptureEnabled = false;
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
	 * Enable keyboard capture mode
	 * When enabled, keyboard events are intercepted and emitted as 'keyDown'/'keyUp' events
	 * instead of being delivered to the focused application
	 * @returns {boolean} - true if enabled successfully
	 */
	enableKeyboardCapture() {
		if (!this._isObserving) {
			throw new Error(
				"Observer must be started before enabling keyboard capture",
			);
		}

		if (this._keyboardCaptureEnabled) {
			return true;
		}

		const result = accessibility_start_keyboard_capture() === 1;
		if (result) {
			this._keyboardCaptureEnabled = true;
			this.emit("keyboardCaptureEnabled");
		}
		return result;
	}

	/**
	 * Disable keyboard capture mode
	 * @returns {boolean} - true if disabled successfully
	 */
	disableKeyboardCapture() {
		if (!this._keyboardCaptureEnabled) {
			return true;
		}

		const result = accessibility_stop_keyboard_capture() === 1;
		if (result) {
			this._keyboardCaptureEnabled = false;
			this.emit("keyboardCaptureDisabled");
		}
		return result;
	}

	/**
	 * Check if keyboard capture is enabled
	 * @returns {boolean}
	 */
	get isKeyboardCaptureEnabled() {
		return this._keyboardCaptureEnabled;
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
					const { eventType } = data;

					// Emit keyboard events by their type
					const keyboardEvents = [
						"keyDown",
						"keyUp",
						"modifierDown",
						"modifierUp",
					];
					if (keyboardEvents.includes(eventType)) {
						this.emit(eventType, data);
					} else if (eventType === "selectionChanged") {
						this.emit("selectionChanged", data);
					} else {
						this.emit("focusChanged", data);
					}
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
		// Stop keyboard capture if enabled
		if (this._keyboardCaptureEnabled) {
			accessibility_stop_keyboard_capture();
			this._keyboardCaptureEnabled = false;
		}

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

// Map macOS key codes to Neovim key names
const KEY_CODE_MAP = {
	// Special keys
	36: "<CR>", // Return
	48: "<Tab>", // Tab
	49: "<Space>", // Space
	51: "<BS>", // Delete (Backspace)
	53: "<Esc>", // Escape
	117: "<Del>", // Forward Delete

	// Arrow keys
	123: "<Left>",
	124: "<Right>",
	125: "<Down>",
	126: "<Up>",

	// Function keys
	122: "<F1>",
	120: "<F2>",
	99: "<F3>",
	118: "<F4>",
	96: "<F5>",
	97: "<F6>",
	98: "<F7>",
	100: "<F8>",
	101: "<F9>",
	109: "<F10>",
	103: "<F11>",
	111: "<F12>",

	// Navigation
	115: "<Home>",
	119: "<End>",
	116: "<PageUp>",
	121: "<PageDown>",
};

/**
 * Convert a key event to Neovim input notation
 */
function keyEventToNvimInput(event) {
	const { keyCode, characters, modifiers = [] } = event;

	// Check if it's a special key or use the character directly
	let key = KEY_CODE_MAP[keyCode];
	if (!key && characters?.length > 0) {
		// Escape special characters for Neovim
		key =
			characters === "<"
				? "<lt>"
				: characters === "\\"
					? "<Bslash>"
					: characters === "|"
						? "<Bar>"
						: characters;
	}

	if (!key) return null;

	// Handle modifiers
	const hasControl = modifiers.includes("control");
	const hasMeta = modifiers.includes("command");
	const hasAlt = modifiers.includes("option");
	const hasShift = modifiers.includes("shift");

	// Build modifier prefix
	let prefix = "";
	if (hasControl) prefix += "C-";
	if (hasMeta) prefix += "D-";
	if (hasAlt) prefix += "A-";

	// For special keys (in angle brackets), add modifiers inside
	if (key.startsWith("<") && key.endsWith(">")) {
		const keyName = key.slice(1, -1);
		if (hasShift && keyName.length > 1) prefix += "S-"; // Only add S- for special keys
		return prefix ? `<${prefix}${keyName}>` : key;
	}

	// For regular characters with modifiers
	return prefix ? `<${prefix}${key}>` : key;
}

/**
 * Convert a character offset to line and column position
 * @param {string} text - The full text content
 * @param {number} offset - Character offset from start of text
 * @returns {{line: number, col: number}} - 1-indexed line and 0-indexed column
 */
function offsetToLineCol(text, offset) {
	let line = 1;
	let col = 0;
	let currentOffset = 0;

	for (let i = 0; i < text.length && currentOffset < offset; i++) {
		if (text[i] === "\n") {
			line++;
			col = 0;
		} else {
			col++;
		}
		currentOffset++;
	}

	return { line, col };
}

/**
 * Convert a line and column position to character offset
 * @param {string[]} lines - Array of lines (from buffer)
 * @param {number} line - 1-indexed line number
 * @param {number} col - 0-indexed column number
 * @returns {number} - Character offset from start of text
 */
function lineColToOffset(lines, line, col) {
	let offset = 0;

	// Add lengths of all lines before the target line (plus 1 for each newline)
	for (let i = 0; i < line - 1 && i < lines.length; i++) {
		offset += lines[i].length + 1; // +1 for newline
	}

	// Add the column offset within the target line
	offset += col;

	return offset;
}

/**
 * Creates a handler for buffer line changes that restores cursor position
 * @param {object} nvim - The Neovim client instance
 * @param {object} observer - The AccessibilityObserver instance to check capture state
 * @returns {Function} - The handler function
 */
function createBufferLinesChangedHandler(nvim, observer) {
	return async function onBufferLinesChanged(
		buffer,
		_tick,
		_start,
		_end,
		_data,
	) {
		// Only sync buffer changes to UI when keyboard capture is enabled
		if (!observer.isKeyboardCaptureEnabled) {
			return;
		}

		// Get all lines from the buffer to write the full content
		const lines = await buffer.lines;
		const text = lines.join("\n");

		// Get the current cursor position from Neovim before setting text
		const win = await nvim.window;
		const [line, col] = await win.cursor;

		// Set the text in the UI
		setFocusedElementText(text);

		// Convert Neovim cursor position to character offset and restore it
		const offset = lineColToOffset(lines, line, col);
		setFocusedElementSelectedTextRange(offset, 0);
	};
}

async function main() {
	const nvim = attach({ socket: "/tmp/nvim.sock" });

	log("Checking accessibility permissions...");

	if (!checkPermissions()) {
		log.error("❌ Accessibility permissions not granted.");
		log.error(
			"   Please enable in: System Settings > Privacy & Security > Accessibility",
		);
		process.exit(1);
	}

	log("✅ Accessibility permissions granted\n");

	// Get the current focused element
	const current = getFocusedElementInfo();
	if (current) {
		const buf = await nvim.buffer;
		await buf.setLines(current.text?.split("\n") ?? [], { start: 0, end: -1 });
	}

	// Create an observer for real-time focus changes
	const observer = new AccessibilityObserver();

	// Subscribe to buffer change events using the neovim-node-client's buffer.listen API
	const buf = await nvim.buffer;
	buf.listen("lines", createBufferLinesChangedHandler(nvim, observer));

	// Track left Command key presses for double-tap toggle
	let lastLeftCommandTime = 0;
	const DOUBLE_TAP_THRESHOLD = 300; // milliseconds
	const LEFT_COMMAND_KEYCODE = 55; // Left Command key

	// Listen for focus change events
	observer.on("focusChanged", async (info) => {
		if (info.isTextEditable) {
			log(`📝 Text field focused: ${info.roleDescription} (capturing input)`);
		} else {
			log(
				`👆 Non-text element focused: ${info.roleDescription} (input passthrough)`,
			);
		}

		if (info.text !== null) {
			const buf = await nvim.buffer;
			await buf.setLines(info.text?.split("\n") ?? [], { start: 0, end: -1 });
		}
	});

	// Listen for selection change events and sync to Neovim
	observer.on("selectionChanged", async (info) => {
		const { selectedTextRange, text } = info;

		// Only handle if we have both selection range and text content
		if (!selectedTextRange || text === null || text === undefined) {
			return;
		}

		const { location, length } = selectedTextRange;

		// Convert character offsets to line/column positions
		const startPos = offsetToLineCol(text, location);
		const endPos = offsetToLineCol(text, location + length);

		try {
			if (length === 0) {
				// No selection, just cursor position - exit visual mode if in it and move cursor
				const mode = await nvim.mode;
				if (mode.mode === "v" || mode.mode === "V" || mode.mode === "\x16") {
					await nvim.input("<Esc>");
				}
				const win = await nvim.window;
				win.cursor = [startPos.line, startPos.col];
			} else {
				// There's a selection - enter visual mode and select the range
				// First, ensure we're in normal mode
				const mode = await nvim.mode;
				if (mode.mode !== "n") {
					await nvim.input("<Esc>");
				}

				// Move cursor to start position
				const win = await nvim.window;
				win.cursor = [startPos.line, startPos.col];

				// Enter visual mode
				await nvim.input("v");

				// Move to end position (end is exclusive, so subtract 1 from column if possible)
				const endCol = endPos.col > 0 ? endPos.col - 1 : endPos.col;
				win.cursor = [endPos.line, endCol];
			}
		} catch (err) {
			log.error("Failed to sync selection to Neovim:", err.message);
		}
	});

	// Listen for modifier key events to detect double-tap of left Command
	observer.on("modifierUp", (event) => {
		// Check for double-tap of left Command to toggle keyboard capture
		if (event.keyCode === LEFT_COMMAND_KEYCODE) {
			const now = Date.now();
			if (now - lastLeftCommandTime < DOUBLE_TAP_THRESHOLD) {
				// Double-tap detected, toggle keyboard capture
				if (observer.isKeyboardCaptureEnabled) {
					observer.disableKeyboardCapture();
				} else {
					observer.enableKeyboardCapture();
				}
				lastLeftCommandTime = 0; // Reset to prevent triple-tap triggering
				return;
			}
			lastLeftCommandTime = now;
		}
	});

	// Listen for key events and send them to Neovim
	observer.on("keyDown", async (event) => {
		// Only send to Neovim if the event was captured (not passed through to the app)
		if (!event.captured) {
			return;
		}

		const nvimInput = keyEventToNvimInput(event);
		if (nvimInput) {
			try {
				await nvim.input(nvimInput);
			} catch (err) {
				log.error("Failed to send key to Neovim:", err.message);
			}
		}
	});

	observer.on("error", (err) => {
		log.error("Error:", err.message);
	});

	observer.on("started", () => {
		log("👀 Started observing focus and text changes...");
		log("   Switch between apps and UI elements to see focus events.");
		log("   Type in a text field to see text change events.");
		log("   Press left Command twice to toggle keyboard capture.");
		log("   Press Ctrl+C to exit.\n");
	});

	observer.on("keyboardCaptureEnabled", () => {
		log("⌨️  Keyboard capture enabled - all input goes to Neovim");
	});

	observer.on("keyboardCaptureDisabled", () => {
		log("⌨️  Keyboard capture disabled");
	});

	observer.on("stopped", () => {
		log("🛑 Stopped observing");
	});

	// Start observing
	try {
		await observer.start();
	} catch (err) {
		log.error("Failed to start observer:", err.message);
		process.exit(1);
	}

	// Enable keyboard capture to redirect all input to Neovim
	try {
		observer.enableKeyboardCapture();
	} catch (err) {
		log.error("Failed to enable keyboard capture:", err.message);
	}

	// Graceful shutdown
	process.on("SIGINT", () => {
		log("\n");
		observer.stop();
		process.exit(0);
	});

	process.on("SIGTERM", () => {
		observer.stop();
		process.exit(0);
	});
}

main().catch(console.error);

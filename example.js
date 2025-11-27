const { checkPermissions, getFocusedElementInfo, AccessibilityObserver } = require('./index');

async function main() {
  console.log('Checking accessibility permissions...');
  
  if (!checkPermissions()) {
    console.error('❌ Accessibility permissions not granted.');
    console.error('   Please enable in: System Settings > Privacy & Security > Accessibility');
    process.exit(1);
  }
  
  console.log('✅ Accessibility permissions granted\n');

  // Get the current focused element
  const current = getFocusedElementInfo();
  console.log('Current focused element:', current);
  console.log('');

  // Create an observer for real-time focus changes
  const observer = new AccessibilityObserver();

  // Listen for focus change events
  observer.on('focusChanged', (info) => {
    console.log('🔄 Focus changed:', info);
  });

  observer.on('error', (err) => {
    console.error('Error:', err.message);
  });

  observer.on('started', () => {
    console.log('👀 Started observing focus changes...');
    console.log('   Switch between apps and UI elements to see events.');
    console.log('   Press Ctrl+C to exit.\n');
  });

  observer.on('stopped', () => {
    console.log('🛑 Stopped observing');
  });

  // Start observing
  try {
    await observer.start();
  } catch (err) {
    console.error('Failed to start observer:', err.message);
    process.exit(1);
  }

  // Graceful shutdown
  process.on('SIGINT', () => {
    console.log('\n');
    observer.stop();
    process.exit(0);
  });

  process.on('SIGTERM', () => {
    observer.stop();
    process.exit(0);
  });
}

main().catch(console.error);


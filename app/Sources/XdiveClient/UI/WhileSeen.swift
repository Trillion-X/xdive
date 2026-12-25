// Nothing has to move or redraw where nobody can see it. The parts that see to that are the shared Mac parts
// (tools/screen-look, ScreenLookMacChrome/Parts/WhileSeen.swift); every file that uses XdiveClient has them by these names.

@_exported import struct ScreenLookMacChrome.ObservedWhileSeen
@_exported import struct ScreenLookMacChrome.TimelineWhileSeen

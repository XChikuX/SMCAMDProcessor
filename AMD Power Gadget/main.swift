//
//  main.swift
//  AMD Power Gadget
//
//  0.7.6 (FR-AS2): Explicit entry point (replaces @NSApplicationMain on AppDelegate).
//  AppleSMC refuses writes from processes that are not root, so the app runs its own
//  executable through the administrator prompt to change an AsusSMC key; that copy is
//  handled here and exits before AppKit starts. A normal launch goes straight to
//  NSApplicationMain, which loads Main.storyboard and its AppDelegate as before.
//
//  0.7.7 (FR-H2): Two more root modes are handled before AppKit starts: "--apg-helper" (the
//  launchd helper, never returns) and "--apg-cpu-write" (the Core Performance Boost toggle).
//

import Cocoa

if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == PrivilegedHelper.flag {
    HelperDaemon.run()
}

if let status = AsusSMCPrivilegedWrite.runIfRequested(CommandLine.arguments) {
    exit(status)
}

if let status = PrivilegedCPUWrite.runIfRequested(CommandLine.arguments) {
    exit(status)
}

_ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)

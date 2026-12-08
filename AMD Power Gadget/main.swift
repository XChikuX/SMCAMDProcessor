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

import Cocoa

if let status = AsusSMCPrivilegedWrite.runIfRequested(CommandLine.arguments) {
    exit(status)
}

_ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)

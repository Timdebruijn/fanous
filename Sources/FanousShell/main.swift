// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import AppKit
import FanousCore

// Before the menu, the window and the engine start (which can register the launchd agent): a FANOUS_HOME that cannot be
// used ends the shell here (AppPaths, exit 64), not at its first path read after those
_ = AppPaths.home
let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.regular)
application.run()

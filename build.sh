#!/bin/sh
#
# Nothing in the Trio algorithm is `public`, so the CLI reaches it with
# `@testable import Trio`. SwiftPM enables testability automatically in
# debug, but a release build of the dependency needs it requested
# explicitly -- and it has to come from the command line, because flags
# declared on our own target do not affect how `Trio` is compiled.
#
set -e
exec swift build -c release -Xswiftc -enable-testing "$@"

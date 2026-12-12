// swift-tools-version: 6.2
// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Dylan Ross.
import PackageDescription

let package=Package(
    name:"NFCStorageCore",
    platforms:[.macOS(.v14),.iOS(.v26)],
    products:[
        .library(name:"NFCStorageCore",targets:["NFCStorageCore"]),
        .library(name:"NFCStorageNFC",targets:["NFCStorageNFC"])
    ],
    targets:[
        .target(name:"NFCStorageCore",path:"App/Core",linkerSettings:[.linkedLibrary("z")]),
        .target(name:"NFCStorageNFC",dependencies:["NFCStorageCore"],path:"App/NFC"),
        .testTarget(name:"NFCStorageCoreTests",dependencies:["NFCStorageCore"],path:"Tests/NFCStorageCoreTests")
    ],
    swiftLanguageModes:[.v5]
)

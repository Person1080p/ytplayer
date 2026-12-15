#if os(iOS)
import Darwin
import Foundation
import ObjectiveC

// The Google Cast iOS SDK (GoogleCast.framework 4.8.x, dynamic) is not linked: `scripts/repack_ipa.py` embeds it in
// Frameworks/ (as it does Python.framework) and the app `dlopen`s it on first use, like `PythonRuntime`. Without it
// (the simulator build, a plain xtool IPA) casting is simply unavailable and the output button is AirPlay only.
//
// The SDK is Objective-C, so it is driven through the Objective-C runtime: the `@objc` protocols below mirror the
// selectors used (from the 4.8.6 headers) and SDK objects are messaged through them. Only methods outside the
// init family go through the mirrors; `alloc`/`init…` go through `objc_msgSend` with explicit ownership
// (`GoogleCastSDK.make`), so ARC's rules for the init family (consumes self, returns +1) are kept exactly.

@objc protocol GCKCastContextClassAPI {
    @objc(setSharedInstanceWithOptions:) func setSharedInstance(withOptions options: AnyObject)
    @objc(sharedInstance) func sharedInstance() -> AnyObject
    @objc(isSharedInstanceInitialized) func isSharedInstanceInitialized() -> Bool
}

@objc protocol GCKCastContextAPI {
    @objc var discoveryManager: AnyObject { get }
    @objc var sessionManager: AnyObject { get }
}

@objc protocol GCKCastOptionsAPI {
    @objc var physicalVolumeButtonsWillControlDeviceVolume: Bool { get set }
    @objc var disableDiscoveryAutostart: Bool { get set }
    @objc var suspendSessionsWhenBackgrounded: Bool { get set }
    @objc var stopReceiverApplicationWhenEndingSession: Bool { get set }
    @objc var disableAnalyticsLogging: Bool { get set }
}

@objc protocol GCKDiscoveryManagerAPI {
    @objc var deviceCount: UInt { get }
    @objc var discoveryActive: Bool { get }
    @objc var passiveScan: Bool { get set }
    @objc(deviceAtIndex:) func device(at index: UInt) -> AnyObject
    @objc func startDiscovery()
    @objc func stopDiscovery()
}

@objc protocol GCKDeviceAPI {
    @objc var friendlyName: String? { get }
    @objc var modelName: String? { get }
    @objc var uniqueID: String { get }
}

@objc protocol GCKSessionManagerAPI {
    @objc var connectionState: Int { get }
    @objc var currentCastSession: AnyObject? { get }
    @objc(startSessionWithDevice:) func startSession(with device: AnyObject) -> Bool
    @objc(endSessionAndStopCasting:) func endSessionAndStopCasting(_ stop: Bool) -> Bool
}

@objc protocol GCKCastSessionAPI {
    @objc var device: AnyObject { get }
    @objc var remoteMediaClient: AnyObject? { get }
    @objc var currentDeviceVolume: Float { get }
    @objc(setDeviceVolume:) func setDeviceVolume(_ volume: Float) -> AnyObject?
}

@objc protocol GCKRemoteMediaClientAPI {
    @objc var mediaStatus: AnyObject? { get }
    @objc(loadMediaWithLoadRequestData:) func loadMedia(with requestData: AnyObject) -> AnyObject?
    @objc func play() -> AnyObject?
    @objc func pause() -> AnyObject?
    @objc func stop() -> AnyObject?
    @objc(seekWithOptions:) func seek(with options: AnyObject) -> AnyObject?
    @objc func approximateStreamPosition() -> Double
}

@objc protocol GCKMediaStatusAPI {
    @objc var playerState: Int { get }
    @objc var idleReason: Int { get }
    @objc var streamPosition: Double { get }
    @objc var mediaInformation: AnyObject? { get }
}

@objc protocol GCKMediaInformationAPI {
    @objc var contentID: String? { get }
    @objc var streamDuration: Double { get }
}

@objc protocol GCKMediaInformationBuilderAPI {
    @objc var contentID: String? { get set }
    @objc var streamType: Int { get set }
    @objc var contentType: String? { get set }
    @objc var metadata: AnyObject? { get set }
    @objc var streamDuration: Double { get set }
    @objc func build() -> AnyObject
}

@objc protocol GCKMediaMetadataAPI {
    @objc(setString:forKey:) func setString(_ value: String, forKey key: String)
    @objc(addImage:) func addImage(_ image: AnyObject)
}

@objc protocol GCKMediaLoadRequestDataBuilderAPI {
    @objc var mediaInformation: AnyObject? { get set }
    @objc var autoplay: NSNumber? { get set }
    @objc var startTime: Double { get set }
    @objc func build() -> AnyObject
}

@objc protocol GCKMediaSeekOptionsAPI {
    @objc var interval: Double { get set }
    @objc var resumeState: Int { get set }
}

/// The loaded SDK: classes, metadata key constants and typed views of its objects.
@MainActor
final class GoogleCastSDK {
    /// The Default Media Receiver: Google's styled receiver app, no developer registration needed.
    static let defaultReceiverAppID = "CC1AD845"

    private static var attempted = false
    private static var loaded: GoogleCastSDK?
    /// Why the SDK isn't available (for the debug log).
    private(set) static var unavailableReason: String?

    let version: String
    private let msgSend: UnsafeMutableRawPointer
    private let keys: (title: String, artist: String, album: String, albumArtist: String)

    /// The SDK, loaded on first use; nil when GoogleCast.framework isn't in the app or isn't the expected version.
    static func load() -> GoogleCastSDK? {
        if attempted { return loaded }
        attempted = true
        guard let frameworks = Bundle.main.privateFrameworksPath else {
            unavailableReason = "no Frameworks folder"
            return nil
        }
        let path = frameworks + "/GoogleCast.framework/GoogleCast"
        guard FileManager.default.fileExists(atPath: path) else {
            unavailableReason = "GoogleCast.framework isn't in this build"
            return nil
        }
        guard dlopen(path, RTLD_NOW) != nil else {
            unavailableReason = "dlopen failed: " + (dlerror().map { String(cString: $0) } ?? "?")
            return nil
        }
        guard let send = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_msgSend") else {  // RTLD_DEFAULT
            unavailableReason = "objc_msgSend not found"
            return nil
        }
        func key(_ name: String) -> String? {
            guard let p = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil }
            return p.assumingMemoryBound(to: NSString?.self).pointee as String?
        }
        guard let title = key("kGCKMetadataKeyTitle"), let artist = key("kGCKMetadataKeyArtist"),
              let album = key("kGCKMetadataKeyAlbumTitle"), let albumArtist = key("kGCKMetadataKeyAlbumArtist") else {
            unavailableReason = "metadata keys missing"
            return nil
        }
        if let missing = checkSelectors() {
            unavailableReason = "unexpected SDK: \(missing)"
            return nil
        }
        let version = Bundle(path: frameworks + "/GoogleCast.framework")?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let sdk = GoogleCastSDK(version: version ?? "?", msgSend: send, keys: (title, artist, album, albumArtist))
        loaded = sdk
        return sdk
    }

    private init(version: String, msgSend: UnsafeMutableRawPointer, keys: (title: String, artist: String, album: String, albumArtist: String)) {
        self.version = version
        self.msgSend = msgSend
        self.keys = keys
    }

    /// Every class and selector this file uses exists (a different SDK build fails here, not with an exception later).
    private static func checkSelectors() -> String? {
        let instance: [String: [String]] = [
            "GCKCastContext": ["discoveryManager", "sessionManager"],
            "GCKCastOptions": ["initWithDiscoveryCriteria:", "setPhysicalVolumeButtonsWillControlDeviceVolume:",
                               "setDisableDiscoveryAutostart:", "setSuspendSessionsWhenBackgrounded:",
                               "setStopReceiverApplicationWhenEndingSession:", "setDisableAnalyticsLogging:"],
            "GCKDiscoveryCriteria": ["initWithApplicationID:"],
            "GCKDiscoveryManager": ["deviceCount", "discoveryActive", "setPassiveScan:", "deviceAtIndex:", "startDiscovery", "stopDiscovery"],
            "GCKDevice": ["friendlyName", "modelName", "uniqueID"],
            "GCKSessionManager": ["connectionState", "currentCastSession", "startSessionWithDevice:", "endSessionAndStopCasting:"],
            "GCKCastSession": ["device", "remoteMediaClient", "currentDeviceVolume", "setDeviceVolume:"],
            "GCKRemoteMediaClient": ["mediaStatus", "loadMediaWithLoadRequestData:", "play", "pause", "stop", "seekWithOptions:",
                                     "approximateStreamPosition"],
            "GCKMediaStatus": ["playerState", "idleReason", "streamPosition", "mediaInformation"],
            "GCKMediaInformation": ["contentID", "streamDuration"],
            "GCKMediaInformationBuilder": ["initWithContentURL:", "setContentID:", "setStreamType:", "setContentType:", "setMetadata:",
                                           "setStreamDuration:", "build"],
            "GCKMediaMetadata": ["initWithMetadataType:", "setString:forKey:", "addImage:"],
            "GCKImage": ["initWithURL:width:height:"],
            "GCKMediaLoadRequestDataBuilder": ["setMediaInformation:", "setAutoplay:", "setStartTime:", "build"],
            "GCKMediaSeekOptions": ["setInterval:", "setResumeState:"],
        ]
        for (name, sels) in instance {
            guard let cls = NSClassFromString(name) else { return "class \(name)" }
            for s in sels where !class_respondsToSelector(cls, NSSelectorFromString(s)) { return "\(name).\(s)" }
        }
        guard let ctx = NSClassFromString("GCKCastContext") else { return "class GCKCastContext" }
        for s in ["setSharedInstanceWithOptions:", "sharedInstance", "isSharedInstanceInitialized"]
        where class_getClassMethod(ctx, NSSelectorFromString(s)) == nil {
            return "GCKCastContext +\(s)"
        }
        return nil
    }

    // MARK: object construction (init family)

    private typealias AllocFn = @convention(c) (UnsafeRawPointer, Selector) -> UnsafeMutableRawPointer?
    private typealias InitFn = @convention(c) (UnsafeMutableRawPointer, Selector) -> UnsafeMutableRawPointer?
    private typealias InitObjFn = @convention(c) (UnsafeMutableRawPointer, Selector, UnsafeRawPointer) -> UnsafeMutableRawPointer?
    private typealias InitIntFn = @convention(c) (UnsafeMutableRawPointer, Selector, Int) -> UnsafeMutableRawPointer?
    private typealias InitObjIntIntFn = @convention(c) (UnsafeMutableRawPointer, Selector, UnsafeRawPointer, Int, Int) -> UnsafeMutableRawPointer?

    private enum InitArgs {
        case none
        case object(AnyObject)
        case integer(Int)
        case objectIntInt(AnyObject, Int, Int)
    }

    /// `[[cls alloc] <selector>…]`. alloc returns +1; the init consumes it and returns +1, which is taken over here.
    private func make(_ className: String, _ selector: String, _ args: InitArgs) -> AnyObject? {
        guard let cls = NSClassFromString(className) else { return nil }
        let clsPtr = UnsafeRawPointer(Unmanaged.passUnretained(cls as AnyObject).toOpaque())
        let alloc = unsafeBitCast(msgSend, to: AllocFn.self)
        guard let raw = alloc(clsPtr, NSSelectorFromString("alloc")) else { return nil }
        let sel = NSSelectorFromString(selector)
        let result: UnsafeMutableRawPointer?
        switch args {
        case .none:
            result = unsafeBitCast(msgSend, to: InitFn.self)(raw, sel)
        case .object(let o):
            result = withExtendedLifetime(o) {
                unsafeBitCast(msgSend, to: InitObjFn.self)(raw, sel, UnsafeRawPointer(Unmanaged.passUnretained(o).toOpaque()))
            }
        case .integer(let i):
            result = unsafeBitCast(msgSend, to: InitIntFn.self)(raw, sel, i)
        case .objectIntInt(let o, let a, let b):
            result = withExtendedLifetime(o) {
                unsafeBitCast(msgSend, to: InitObjIntIntFn.self)(raw, sel, UnsafeRawPointer(Unmanaged.passUnretained(o).toOpaque()), a, b)
            }
        }
        return result.map { Unmanaged<AnyObject>.fromOpaque($0).takeRetainedValue() }
    }

    // MARK: context

    /// Sets up the shared `GCKCastContext` once (Default Media Receiver, discovery started by the app, sessions kept
    /// in the background, volume buttons drive the receiver).
    func context() -> GCKCastContextAPI? {
        guard let cls = NSClassFromString("GCKCastContext") else { return nil }
        let klass = unsafeBitCast(cls as AnyObject, to: GCKCastContextClassAPI.self)
        if !klass.isSharedInstanceInitialized() {
            guard let criteria = make("GCKDiscoveryCriteria", "initWithApplicationID:", .object(Self.defaultReceiverAppID as NSString)),
                  let optionsObj = make("GCKCastOptions", "initWithDiscoveryCriteria:", .object(criteria)) else { return nil }
            let options = unsafeBitCast(optionsObj, to: GCKCastOptionsAPI.self)
            options.physicalVolumeButtonsWillControlDeviceVolume = true
            options.disableDiscoveryAutostart = true
            // The phone keeps a silent audio loop while casting, so the app (and this session) stays alive locked.
            options.suspendSessionsWhenBackgrounded = false
            options.stopReceiverApplicationWhenEndingSession = true
            options.disableAnalyticsLogging = true
            klass.setSharedInstance(withOptions: optionsObj)
        }
        return unsafeBitCast(klass.sharedInstance(), to: GCKCastContextAPI.self)
    }

    // MARK: media

    struct Media {
        var url: URL
        var contentType: String
        var isLive: Bool
        var duration: Double?
        var title: String
        var artist: String
        var album: String?
        var artwork: URL?
    }

    /// A `GCKMediaLoadRequestData` for the Default Media Receiver: music-track metadata + cover.
    func loadRequest(_ m: Media, autoplay: Bool, startAt: Double) -> AnyObject? {
        guard let metaObj = make("GCKMediaMetadata", "initWithMetadataType:", .integer(3)),  // MusicTrack
              let builderObj = make("GCKMediaInformationBuilder", "initWithContentURL:", .object(m.url as NSURL)),
              let requestObj = make("GCKMediaLoadRequestDataBuilder", "init", .none) else { return nil }
        let meta = unsafeBitCast(metaObj, to: GCKMediaMetadataAPI.self)
        meta.setString(m.title, forKey: keys.title)
        if !m.artist.isEmpty {
            meta.setString(m.artist, forKey: keys.artist)
            meta.setString(m.artist, forKey: keys.albumArtist)
        }
        if let album = m.album, !album.isEmpty { meta.setString(album, forKey: keys.album) }
        if let art = m.artwork, let image = make("GCKImage", "initWithURL:width:height:", .objectIntInt(art as NSURL, 544, 544)) {
            meta.addImage(image)
        }
        let builder = unsafeBitCast(builderObj, to: GCKMediaInformationBuilderAPI.self)
        builder.contentID = m.url.absoluteString
        builder.streamType = m.isLive ? 2 : 1
        builder.contentType = m.contentType
        builder.metadata = metaObj
        if let d = m.duration, d > 0, d.isFinite, !m.isLive { builder.streamDuration = d }
        let info = builder.build()
        let request = unsafeBitCast(requestObj, to: GCKMediaLoadRequestDataBuilderAPI.self)
        request.mediaInformation = info
        request.autoplay = NSNumber(value: autoplay)
        request.startTime = max(0, startAt)
        return request.build()
    }

    func seekOptions(to seconds: Double, resume: Bool?) -> AnyObject? {
        guard let obj = make("GCKMediaSeekOptions", "init", .none) else { return nil }
        let o = unsafeBitCast(obj, to: GCKMediaSeekOptionsAPI.self)
        o.interval = max(0, seconds)
        o.resumeState = resume == nil ? 0 : resume! ? 1 : 2
        return obj
    }
}

/// Typed views of SDK objects (every value here came from the SDK, so the mirrors match).
@MainActor
enum GCK {
    static func device(_ o: AnyObject) -> GCKDeviceAPI { unsafeBitCast(o, to: GCKDeviceAPI.self) }
    static func discovery(_ o: AnyObject) -> GCKDiscoveryManagerAPI { unsafeBitCast(o, to: GCKDiscoveryManagerAPI.self) }
    static func sessions(_ o: AnyObject) -> GCKSessionManagerAPI { unsafeBitCast(o, to: GCKSessionManagerAPI.self) }
    static func session(_ o: AnyObject) -> GCKCastSessionAPI { unsafeBitCast(o, to: GCKCastSessionAPI.self) }
    static func media(_ o: AnyObject) -> GCKRemoteMediaClientAPI { unsafeBitCast(o, to: GCKRemoteMediaClientAPI.self) }
    static func status(_ o: AnyObject) -> GCKMediaStatusAPI { unsafeBitCast(o, to: GCKMediaStatusAPI.self) }
    static func info(_ o: AnyObject) -> GCKMediaInformationAPI { unsafeBitCast(o, to: GCKMediaInformationAPI.self) }
}
#endif

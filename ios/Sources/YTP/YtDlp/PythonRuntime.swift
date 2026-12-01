#if os(iOS)
import Foundation
import Darwin

/// The embedded CPython 3.13 (BeeWare Python-Apple-support), loaded with `dlopen` from
/// `YTP.app/Frameworks/Python.framework` and driven through a handful of C API functions looked up with `dlsym`.
///
/// Why dlopen instead of linking: the app target builds without Python headers or a binary target (xtool/SwiftPM
/// stay untouched, Linux builds unaffected), and a build without the embedded runtime (plain `xtool dev build`,
/// no `scripts/package-ipa.sh`) still runs: `load()` fails and the resolver falls back to the InnerTube ladder.
///
/// Bundle layout (written by scripts/repack_ipa.py):
///   Frameworks/Python.framework/Python      libpython
///   Frameworks/<ext>.framework/<ext>        stdlib extension modules (found via python/lib/.../<ext>.fwork)
///   python/lib/python3.13/                  stdlib (.pyc)
///   python/app/                             ytp_ytdlp.py, yt_dlp/, certifi/
///
/// Threading: every Python call runs on one dedicated thread (`PythonThread`), serially. The GIL is released
/// after initialization and taken per call with `PyGILState_Ensure`, so threads Python itself starts still run.
final class PythonRuntime: @unchecked Sendable {
    static let shared = PythonRuntime()

    struct LoadError: Error, CustomStringConvertible {
        let description: String
    }

    /// Python home inside the app bundle.
    static var home: URL { Bundle.main.bundleURL.appendingPathComponent("python", isDirectory: true) }
    static var appDirectory: URL { home.appendingPathComponent("app", isDirectory: true) }
    static var frameworkBinary: URL? {
        Bundle.main.privateFrameworksURL?.appendingPathComponent("Python.framework/Python")
    }
    /// True when this build carries the embedded runtime (does not load it).
    static var isBundled: Bool {
        guard let fw = frameworkBinary else { return false }
        return FileManager.default.fileExists(atPath: fw.path)
            && FileManager.default.fileExists(atPath: appDirectory.appendingPathComponent("ytp_ytdlp.py").path)
    }

    /// Set while Python starts (see `initialize`); holds `buildStamp`.
    static let initMarkerKey = "ytp.python.starting"
    /// Identifies this build, so a new build (a fixed bundle) gets another try.
    static var buildStamp: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let binary = Bundle.main.executableURL.flatMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]) }?
            .contentModificationDate.map { String(Int($0.timeIntervalSince1970)) } ?? "?"
        return "\(version)|\(build)|\(binary)"
    }

    private let thread = PythonThread()
    /// Touched only on the Python thread.
    private var api: PythonAPI?
    private var loadError: String?

    private init() {}

    /// Initializes the interpreter once (on the Python thread). `extraPath` entries go first on `sys.path`.
    /// `environment` is applied with `setenv` before `Py_InitializeEx`. Later calls return the first outcome.
    func load(extraPath: [String], environment: [String: String]) async throws {
        try await thread.run { [self] in
            if api != nil { return }
            if let loadError { throw LoadError(description: loadError) }
            do {
                api = try initialize(extraPath: extraPath, environment: environment)
            } catch let e as LoadError {
                loadError = e.description
                throw e
            }
        }
    }

    /// Calls `ytp_ytdlp.<function>(*args)` with string arguments; the function returns a string (JSON).
    func call(_ function: String, _ args: [String]) async throws -> String {
        try await thread.run { [self] in
            guard let api else { throw LoadError(description: loadError ?? "Python is not initialized") }
            return try api.callDriver(function, args)
        }
    }

    // MARK: Initialization (Python thread)

    private func initialize(extraPath: [String], environment: [String: String]) throws -> PythonAPI {
        guard let fw = Self.frameworkBinary, FileManager.default.fileExists(atPath: fw.path) else {
            throw LoadError(description: "This build has no embedded Python (package it with scripts/package-ipa.sh)")
        }
        let home = Self.home
        let stdlib = home.appendingPathComponent("lib/python3.13", isDirectory: true)
        guard FileManager.default.fileExists(atPath: stdlib.appendingPathComponent("os.pyc").path)
            || FileManager.default.fileExists(atPath: stdlib.appendingPathComponent("os.py").path) else {
            throw LoadError(description: "The embedded Python standard library is missing")
        }
        let path = (extraPath + [Self.appDirectory.path]).joined(separator: ":")
        var env = environment
        env["PYTHONHOME"] = home.path
        env["PYTHONPATH"] = path
        env["PYTHONNOUSERSITE"] = "1"
        env["PYTHONUTF8"] = "1"
        env["PYTHONUNBUFFERED"] = "1"
        for (k, v) in env { setenv(k, v, 1) }

        // Py_InitializeEx aborts the process on a fatal error (e.g. a broken stdlib in the bundle) instead of
        // returning one. A marker written before it and cleared after the bootstrap turns a crash into a fallback:
        // if the last two launches of this build died in here, don't try again (the InnerTube ladder is used). Two,
        // so one app kill during start-up doesn't switch yt-dlp off.
        let marker = Self.initMarkerKey
        let build = Self.buildStamp
        let previous = UserDefaults.standard.string(forKey: marker)?.split(separator: "#", maxSplits: 1).map(String.init) ?? []
        let strikes = previous.count == 2 && previous[0] == build ? Int(previous[1]) ?? 0 : 0
        if strikes >= 2 {
            throw LoadError(description: "The embedded Python crashed while starting; yt-dlp is off for this build")
        }
        UserDefaults.standard.set("\(build)#\(strikes + 1)", forKey: marker)
        UserDefaults.standard.synchronize()
        defer { UserDefaults.standard.removeObject(forKey: marker) }   // any return or throw is not a crash

        guard let handle = dlopen(fw.path, RTLD_NOW | RTLD_GLOBAL) else {
            throw LoadError(description: "dlopen Python failed: \(String(cString: dlerror()))")
        }
        let api = try PythonAPI(handle: handle)
        if api.isInitialized() == 0 {
            api.initializeEx(0)   // 0: leave signal handlers to the app
        }
        guard api.isInitialized() != 0 else { throw LoadError(description: "Py_InitializeEx failed") }

        // AppleFrameworkLoader resolves .fwork files against dirname(sys.executable); pin it to the app binary.
        let exe = Bundle.main.executablePath ?? Bundle.main.bundleURL.appendingPathComponent("YTP").path
        let boot = """
        import sys
        sys.executable = \(PythonAPI.literal(exe))
        sys.argv = ['YTP']
        try:
            import ytp_ytdlp
            sys._ytp_boot_error = None
        except BaseException:
            import traceback
            sys._ytp_boot_error = traceback.format_exc()
        """
        if api.runSimpleString(boot) != 0 {
            _ = api.saveThread()
            throw LoadError(description: "The Python bootstrap failed")
        }
        if let err = api.sysString("_ytp_boot_error") {
            _ = api.saveThread()
            throw LoadError(description: "Importing the yt-dlp driver failed: \(err)")
        }
        _ = api.saveThread()   // release the GIL; each call takes it with PyGILState_Ensure
        return api
    }
}

/// The C API subset, resolved with dlsym. Only plain functions with stable signatures (no structs, no varargs).
struct PythonAPI: @unchecked Sendable {
    typealias Obj = OpaquePointer

    let initializeEx: @convention(c) (Int32) -> Void
    let isInitialized: @convention(c) () -> Int32
    let saveThread: @convention(c) () -> OpaquePointer?
    let gilEnsure: @convention(c) () -> Int32
    let gilRelease: @convention(c) (Int32) -> Void
    let runSimpleString: @convention(c) (UnsafePointer<CChar>) -> Int32
    let importModule: @convention(c) (UnsafePointer<CChar>) -> Obj?
    let getAttr: @convention(c) (Obj, UnsafePointer<CChar>) -> Obj?
    let unicodeFromString: @convention(c) (UnsafePointer<CChar>) -> Obj?
    let unicodeAsUTF8: @convention(c) (Obj) -> UnsafePointer<CChar>?
    let tupleNew: @convention(c) (Int) -> Obj?
    let tupleSetItem: @convention(c) (Obj, Int, Obj) -> Int32
    let callObject: @convention(c) (Obj, Obj?) -> Obj?
    let objectStr: @convention(c) (Obj) -> Obj?
    let decRef: @convention(c) (Obj?) -> Void
    let errOccurred: @convention(c) () -> Obj?
    let errClear: @convention(c) () -> Void
    let sysGetObject: @convention(c) (UnsafePointer<CChar>) -> Obj?

    init(handle: UnsafeMutableRawPointer) throws {
        func sym<T>(_ name: String, _: T.Type = T.self) throws -> T {
            guard let p = dlsym(handle, name) else {
                throw PythonRuntime.LoadError(description: "Python symbol \(name) missing")
            }
            return unsafeBitCast(p, to: T.self)
        }
        initializeEx = try sym("Py_InitializeEx")
        isInitialized = try sym("Py_IsInitialized")
        saveThread = try sym("PyEval_SaveThread")
        gilEnsure = try sym("PyGILState_Ensure")
        gilRelease = try sym("PyGILState_Release")
        runSimpleString = try sym("PyRun_SimpleString")
        importModule = try sym("PyImport_ImportModule")
        getAttr = try sym("PyObject_GetAttrString")
        unicodeFromString = try sym("PyUnicode_FromString")
        unicodeAsUTF8 = try sym("PyUnicode_AsUTF8")
        tupleNew = try sym("PyTuple_New")
        tupleSetItem = try sym("PyTuple_SetItem")
        callObject = try sym("PyObject_CallObject")
        objectStr = try sym("PyObject_Str")
        decRef = try sym("Py_DecRef")
        errOccurred = try sym("PyErr_Occurred")
        errClear = try sym("PyErr_Clear")
        sysGetObject = try sym("PySys_GetObject")
    }

    /// A Python string literal (JSON string syntax is valid Python for any text). Slashes must stay unescaped:
    /// Foundation's default `\/` is not a Python escape and would leave a backslash before every `/`, and a broken
    /// `sys.executable` makes every `.fwork` extension module (ssl, hashlib, …) fail to load.
    static func literal(_ s: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = (try? encoder.encode(s)) ?? Data("\"\"".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// `str(sys.<name>)` or nil when unset/None. Caller holds the GIL.
    func sysString(_ name: String) -> String? {
        guard let o = sysGetObject(name) else { return nil }   // borrowed
        let s = string(o)
        return s == "None" ? nil : s
    }

    /// `str(o)` as a Swift string. Caller holds the GIL; `o` is not consumed.
    func string(_ o: Obj) -> String? {
        guard let s = objectStr(o) else { errClear(); return nil }
        defer { decRef(s) }
        guard let c = unicodeAsUTF8(s) else { errClear(); return nil }
        return String(cString: c)
    }

    /// `ytp_ytdlp.<function>(*args)` → str. Takes the GIL for the call.
    func callDriver(_ function: String, _ args: [String]) throws -> String {
        let state = gilEnsure()
        defer { gilRelease(state) }
        guard let module = importModule("ytp_ytdlp") else {
            errClear()
            throw PythonRuntime.LoadError(description: "ytp_ytdlp is not importable")
        }
        defer { decRef(module) }
        guard let fn = getAttr(module, function) else {
            errClear()
            throw PythonRuntime.LoadError(description: "ytp_ytdlp.\(function) missing")
        }
        defer { decRef(fn) }
        guard let tuple = tupleNew(args.count) else { errClear(); throw PythonRuntime.LoadError(description: "PyTuple_New failed") }
        defer { decRef(tuple) }
        for (i, a) in args.enumerated() {
            guard let s = unicodeFromString(a) else { errClear(); throw PythonRuntime.LoadError(description: "bad argument") }
            _ = tupleSetItem(tuple, i, s)   // steals `s`
        }
        guard let result = callObject(fn, tuple) else {
            errClear()   // the driver catches everything itself; this is a bug in the bridge or driver
            throw PythonRuntime.LoadError(description: "ytp_ytdlp.\(function) raised")
        }
        defer { decRef(result) }
        guard let c = unicodeAsUTF8(result) else {
            errClear()
            throw PythonRuntime.LoadError(description: "ytp_ytdlp.\(function) returned a non-string")
        }
        return String(cString: c)
    }
}

/// One long-lived thread with a FIFO of jobs. A big stack: CPython's recursion (regex compiler, json, yt-dlp's
/// traversal helpers) overflows the 512 KiB default of secondary threads.
final class PythonThread: @unchecked Sendable {
    private let condition = NSCondition()
    private var jobs: [@Sendable () -> Void] = []
    private var started = false

    func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            submit { cont.resume(with: Result { try body() }) }
        }
    }

    private func submit(_ job: @escaping @Sendable () -> Void) {
        condition.lock()
        jobs.append(job)
        if !started {
            started = true
            let t = Thread { [self] in loop() }
            t.name = "com.ytp.python"
            t.stackSize = 16 << 20
            t.qualityOfService = .userInitiated
            t.start()
        }
        condition.signal()
        condition.unlock()
    }

    private func loop() {
        while true {
            condition.lock()
            while jobs.isEmpty { condition.wait() }
            let job = jobs.removeFirst()
            condition.unlock()
            autoreleasepool { job() }
        }
    }
}
#endif

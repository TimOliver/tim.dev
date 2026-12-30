// `site`: everything around generating the site - images, minifying,
// checking, deploying and previewing. Run through Scripts/site, which builds
// it optimised:  Scripts/site <command> [options]

import ArgumentParser
import Foundation
import SiteTools

@main
enum Entry {
    static func main() {
        // swift-jpeg's output depends on Dictionary order, which Swift seeds
        // randomly per process. Fixed hashing makes every encode, and so
        // every build, byte-for-byte reproducible.
        if ProcessInfo.processInfo.environment["SWIFT_DETERMINISTIC_HASHING"] == nil {
            setenv("SWIFT_DETERMINISTIC_HASHING", "1", 1)
            let path = ProcessInfo.processInfo.arguments[0]
            let executable = path.contains("/") ? path : Bundle.main.executablePath ?? path
            var argv = ProcessInfo.processInfo.arguments.map { strdup($0) } + [nil]
            execv(executable, &argv)
            FileHandle.standardError.write(Data("site: couldn't relaunch with deterministic hashing\n".utf8))
            exit(1)
        }
        Site.main()
    }
}

struct Site: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Build, check, preview and deploy tim.dev.",
        subcommands: [Posters.self, Media.self, Minify.self, Check.self, Serve.self, Deploy.self, Announce.self, Strip.self, Heroes.self])
}

/// Runs a tool body, turning a ToolError into its message and exit status 1.
func runTool(_ body: () throws -> Int32) throws {
    let status: Int32
    do {
        status = try body()
    } catch let error as ToolError {
        FileHandle.standardError.write(Data("\(error)\n".utf8))
        throw ExitCode.failure
    }
    if status != 0 { throw ExitCode(status) }
}

struct Posters: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Save a local poster for every YouTube video embedded in a post (only new ones are fetched).")
    func run() throws { try runTool { try YouTubePosters.run(); return 0 } }
}

struct Media: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Make the responsive image variants and blur placeholders, and write media-manifest.json.")
    func run() throws { try runTool { try MediaPipeline().run(); return 0 } }
}

struct Minify: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Minify the site's own CSS and JS in a build, in place.")
    @Argument(help: "The build folder.") var build = "Build"
    func run() throws { try runTool { try AssetMinifier.run(build: URL(fileURLWithPath: build)) } }
}

struct Check: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Check a build's routes, assets, metadata, article images, feeds and sitemap (offline).")
    @Argument(help: "The build folder.") var build = "Build"
    func run() throws { try runTool { try SiteChecker.run(build: URL(fileURLWithPath: build)) } }
}

struct Serve: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Serve a folder on localhost with all caching disabled (Safari otherwise serves stale CSS/JS).")
    @Argument(help: "The folder to serve.") var directory = "Build"
    @Argument(help: "The port.") var port: UInt16 = 8000
    func run() throws { try runTool { try DevServer.serve(URL(fileURLWithPath: directory), port: port) } }
}

struct Deploy: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Sync a build to the Bunny storage zone, uploading only what changed, then purge the CDN.",
        discussion: DeployCommand.help)
    @Flag(help: "Print the plan, change nothing.") var dryRun = false
    @Option(help: "The build folder.") var build = Repo.root.appendingPathComponent("Build").path
    @Option(help: "Use a local folder as the storage zone.") var against: String?
    @Flag(help: "Allow deleting over a quarter of the zone.") var force = false
    func run() throws {
        try runTool {
            try DeployCommand.run(build: URL(fileURLWithPath: build), against: against.map { URL(fileURLWithPath: $0) },
                                  dryRun: dryRun, force: force)
            return 0
        }
    }
}

struct Announce: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Show this week's iComics posts as notices in the app, and take old ones down.",
        discussion: AppNoticesCommand.help)
    @Flag(help: "Print the plan, change nothing.") var dryRun = false
    func run() throws {
        try runTool {
            try AppNoticesCommand.run(content: Repo.root.appendingPathComponent("Content/posts"),
                                      assets: Repo.root.appendingPathComponent("Assets"), dryRun: dryRun)
            return 0
        }
    }
}

struct Strip: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Remove private metadata (EXIF, GPS, XMP, IPTC, comments) from JPEGs and PNGs, losslessly.",
        discussion: "With no paths, sweeps every original under Assets/img/ (variants are rebuilt from them).")
    @Argument(help: "Images to strip.") var paths: [String] = []
    func run() throws { try runTool { MetadataStripper.run(paths: paths) } }
}

struct Heroes: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Compose the app hero images (Assets/img/apps/<slug>/hero.jpg) from Tim's bezelled screenshots.")
    @Option(help: "Where the bezel PNGs are (searched recursively).")
    var frames = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/App-PNGs/hero-frames").path
    @Argument(help: "Only these heroes (default: all).") var slugs: [String] = []
    func run() throws { try runTool { try AppHeroes.run(slugs: slugs, frames: URL(fileURLWithPath: frames)); return 0 } }
}

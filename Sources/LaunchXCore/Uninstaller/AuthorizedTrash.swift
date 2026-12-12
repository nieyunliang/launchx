import Foundation

/// 在普通回收被拒绝时，由 macOS 请求管理员授权，再把已确认的项目移入当前用户的废纸篓。
enum AuthorizedTrash {
    private struct Item: Sendable {
        let original: URL
        let source: URL
        let name: String
        let device: Int32
        let inode: UInt64
    }

    static func move(_ urls: [URL]) async throws -> [URL: URL] {
        try await Task.detached(priority: .userInitiated) {
            try move(
                urls,
                trash: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash"),
                requestAuthorization: true
            )
        }.value
    }

    // 单独传入废纸篓和授权方式，便于用测试目录跑完整移动流程。
    static func move(_ urls: [URL], trash: URL, requestAuthorization: Bool) throws -> [URL: URL] {
        let trash = trash.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(trash.lastPathComponent, isDirectory: true)
        var info = stat()
        let userID = getuid()
        guard lstat(trash.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == userID else {
            throw FinderActionError.trashRejected(trash.path)
        }

        var usedNames: Set<String> = []
        var items: [Item] = []
        for url in urls {
            let name = url.lastPathComponent
            guard url.isFileURL, !name.isEmpty, name != ".", name != "..", name != "/" else { continue }
            let source = url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(name)
            var sourceInfo = stat()
            guard lstat(source.path, &sourceInfo) == 0, sourceInfo.st_dev == info.st_dev else { continue }
            var destinationName = name
            while !usedNames.insert(destinationName.precomposedStringWithCanonicalMapping.lowercased()).inserted {
                destinationName = "\(UUID().uuidString)-\(name)"
            }
            items.append(Item(original: url, source: source, name: destinationName,
                              device: sourceInfo.st_dev, inode: sourceInfo.st_ino))
        }
        guard !items.isEmpty else { return [:] }

        let folder = "LaunchX-\(UUID().uuidString)"
        let arguments = [moveScript, trash.path, folder, String(userID), String(info.st_dev), String(info.st_ino)]
            + items.flatMap { [$0.source.path, $0.name, String($0.device), String($0.inode)] }
        let process = Process()
        if requestAuthorization {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", authorizationScript] + arguments
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            process.arguments = ["-e"] + arguments
        }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let response = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            if response.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("(-128)") {
                throw FinderActionError.trashAuthorizationCancelled
            }
            throw FinderActionError.authorizedTrashFailed(response.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        let destinationFolder = trash.appendingPathComponent(folder, isDirectory: true)
        var moved: [URL: URL] = [:]
        for line in response.split(whereSeparator: \.isNewline) {
            guard let index = Int(line), items.indices.contains(index) else { continue }
            let item = items[index]
            let destination = destinationFolder.appendingPathComponent(item.name)
            var destinationInfo = stat()
            guard lstat(destination.path, &destinationInfo) == 0,
                  destinationInfo.st_dev == item.device, destinationInfo.st_ino == item.inode,
                  lstat(item.original.path, &destinationInfo) == -1, errno == ENOENT || errno == ENOTDIR
            else { continue }
            moved[item.original] = destination
        }
        return moved
    }

    private static let authorizationScript = """
    on run argv
        set commandText to "/usr/bin/env -i /usr/bin/perl -e"
        repeat with argumentValue in argv
            set commandText to commandText & " " & quoted form of (contents of argumentValue)
        end repeat
        return do shell script commandText with administrator privileges without altering line endings
    end run
    """

    // 固定脚本，路径以参数传入。rename 只做同卷移动，并保留文件属性。
    // 临时目录由执行者创建并独占，回收结束后交还废纸篓所属的用户。
    private static let moveScript = #"""
    use strict;
    use warnings;

    my ($trash, $folder, $uid, $device, $inode, @items) = @ARGV;
    chdir($trash) or die "Cannot open Trash: $!";
    my @trash_info = stat(".");
    die "Trash changed" unless @trash_info && $trash_info[0] == $device
        && $trash_info[1] == $inode && $trash_info[4] == $uid;
    umask(0077);
    mkdir($folder, 0700) or die "Cannot create Trash folder: $!";
    chdir($folder) or die "Cannot open Trash folder: $!";
    my @folder_info = stat(".");
    die "Trash folder changed" unless @folder_info && $folder_info[4] == $>
        && ($folder_info[2] & 0777) == 0700;

    my @moved;
    my $index = 0;
    while (@items) {
        my ($source, $name, $source_device, $source_inode) = splice(@items, 0, 4);
        my @source_info = lstat($source);
        if (@source_info && $source_info[0] == $device && $source_info[0] == $source_device
            && $source_info[1] == $source_inode && !lstat("./$name") && rename($source, "./$name")) {
            push @moved, $index;
        }
        ++$index;
    }
    if (@moved) {
        if ($uid != $>) {
            chown($uid, -1, ".") or die "Cannot hand back Trash folder: $!";
        }
        print join("\n", @moved);
    } else {
        chdir("..") and rmdir($folder);
    }
    """#
}

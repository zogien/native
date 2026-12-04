#pragma once
#import <Foundation/Foundation.h>
#include <copyfile.h>
#include <fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

// Lock on creation so another instance's startup cleanup cannot unlink an
// active download before the host records it.
static inline int NativeUpdateCreateArchive(NSString *path) {
    return open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_EXLOCK | O_NOFOLLOW | O_CLOEXEC, 0600);
}

static inline NSFileHandle *NativeUpdateKeepDownload(NSString *source, NSString *path, uint64_t size) {
    int input = open(source.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (input < 0) return nil;
    struct stat st;
    int output = -1;
    if (!fstat(input, &st) && S_ISREG(st.st_mode) && st.st_size >= 0 && (uint64_t)st.st_size == size)
        output = NativeUpdateCreateArchive(path);
    BOOL ok = output >= 0 && !fcopyfile(input, output, NULL, COPYFILE_DATA);
    close(input);
    if (!ok) {
        if (output >= 0) { unlink(path.fileSystemRepresentation); close(output); }
        return nil;
    }
    return [[NSFileHandle alloc] initWithFileDescriptor:output closeOnDealloc:YES];
}

static inline void NativeUpdateCleanArchives(NSString *tmp, NSString *identifier) {
    if (!identifier.length) return;
    NSString *prefix = [NSString stringWithFormat:@"native-update-%@-", identifier];
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:tmp error:NULL]) {
        if (![name hasPrefix:prefix] || ![name hasSuffix:@".zip"] || name.length != prefix.length + 40) continue;
        if (![[NSUUID alloc] initWithUUIDString:[name substringWithRange:NSMakeRange(prefix.length, 36)]]) continue;
        NSString *path = [tmp stringByAppendingPathComponent:name];
        int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);
        if (fd < 0) continue;
        struct stat st;
        if (!fstat(fd, &st) && S_ISREG(st.st_mode) && !flock(fd, LOCK_EX | LOCK_NB)) unlink(path.fileSystemRepresentation);
        close(fd);
    }
}

static inline NSString *NativeUpdateTakeResult(NSString *resultPath, NSString *runningVersion) {
    NSString *record = [NSString stringWithContentsOfFile:resultPath encoding:NSUTF8StringEncoding error:NULL];
    if (!record) return nil;
    [[NSFileManager defaultManager] removeItemAtPath:resultPath error:NULL];
    NSString *line = [record stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([line hasPrefix:@"pending "]) {
        NSArray *parts = [line componentsSeparatedByString:@" "];
        if (parts.count != 3 || ![parts[2] isEqual:runningVersion]) return nil;
        return [line substringFromIndex:8];
    }
    if (![line hasPrefix:@"updated "]) return nil;
    return [line substringFromIndex:8];
}

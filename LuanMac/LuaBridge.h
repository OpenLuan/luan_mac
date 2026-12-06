#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface LuaBridge : NSObject

@property (nonatomic, copy, nullable) void (^outputHandler)(NSString *chunk);

- (void)runWithDocumentRoot:(NSString *)documentRoot
                        env:(nullable NSDictionary<NSString *, NSString *> *)env;

// Execute a Lua chunk with the same embedded runtime and module search path.
// Set LUAN_EXEC_SCRIPT or LUAN_EXEC_CODE in env before calling.
- (void)runScriptWithDocumentRoot:(NSString *)documentRoot
                               env:(nullable NSDictionary<NSString *, NSString *> *)env;

- (void)stop;

// Returns StateData->count for the current Lua state (0 if not running).
- (int)refCount;

// Process-wide metrics. Lua memory is the allocator's currently used memory.
// RSS is resident size, not macOS physical-footprint accounting; failure returns SIZE_MAX.
// CPU usage is averaged since the previous call; the first/failed sample returns -1.
// CPU sampling maintains a baseline and is intended for the serialized status poller.
+ (size_t)currentLuaMemKB;
+ (size_t)currentRSSBytes;
+ (double)currentCPUPercent;

@end

// Configure once before starting the bridge; CLI and native warnings share resources.
void LuanSetLocalizationBundle(NSBundle *bundle);
void LuanSetLogToStderr(BOOL enabled);
void LuanOpenLogFile(NSString *documentRoot);
void LuanCloseLogFile(void);
void LuanLogWrite(NSString *msg);

NS_ASSUME_NONNULL_END

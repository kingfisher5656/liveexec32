#import <UIKit/UIKit.h>

@class LC32GameEntry;

NS_ASSUME_NONNULL_BEGIN

/** LiveExec32's launcher screen: the LiveExec32.env switches with their
 * Advanced page, and one game's own settings page
 * (LiveExec32-Games/<app>.env). */
@interface LC32SettingsViewController : UITableViewController
/** about: what the app is for, behind the title bar's "i". warning: a problem
 * that keeps games from running, shown at the top. */
- (instancetype)initWithSettingsPath:(NSString *)path about:(NSString *)about
    warning:(nullable NSString *)warning;
/** path is the global LiveExec32.env, shown as what the game inherits. */
- (instancetype)initWithGame:(LC32GameEntry *)game settingsPath:(NSString *)path;
@end

NS_ASSUME_NONNULL_END

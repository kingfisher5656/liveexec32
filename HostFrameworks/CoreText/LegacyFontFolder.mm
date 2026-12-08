#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dirent.h>
#include <errno.h>
#include <limits.h>
#include <string>
#include <sys/stat.h>
#include <unistd.h>

/* Up to iOS 7 the system fonts were files in /System/Library/Fonts/Cache, and
 * Unity 3/4 drew dynamic text by listing that folder: it knows the fonts by
 * their iOS 4-7 file names (a built-in table; any other name is opened to read
 * it) and renders them with its own FreeType. iOS 8 moved the files, so such a
 * game found no system font at all and drew only the letters in the fonts it
 * ships: Time Tangle's Korean menu buttons showed nothing but their "!".
 *
 * Give the guest that folder: the old file names as links to the files
 * CoreText reports for the same fonts now. Built once, when a guest first
 * names the folder; LC32_LEGACY_FONT_FOLDER=0 turns it off. */
namespace {

struct LegacyFont {
    const char *file;        // Without extension; the real file's is used.
    const char *postScript;
    const char *substitute = nullptr;   // When iOS no longer has that font.
};

constexpr LegacyFont LegacyFonts[] = {
    // Unity's fallbacks for letters a font lacks.
    {"AppleGothic", "AppleGothic", "AppleSDGothicNeo-Regular"},
    {"AppleSDGothicNeoMedium", "AppleSDGothicNeo-Medium"},
    {"AppleSDGothicNeoBold", "AppleSDGothicNeo-Bold"},
    {"HiraginoKakuGothicProNW3", "HiraKakuProN-W3"},
    {"HiraginoKakuGothicProNW6", "HiraKakuProN-W6"},
    {"STHeiti-Light", "STHeitiTC-Light"},
    {"STHeiti-Medium", "STHeitiTC-Medium"},
    {"GeezaPro", "GeezaPro"},
    {"Thonburi", "Thonburi"},
    {"ArialHB", "ArialHebrew"},
    // Families games name themselves.
    {"Arial", "ArialMT"},
    {"ArialBold", "Arial-BoldMT"},
    {"ArialItalic", "Arial-ItalicMT"},
    {"ArialBoldItalic", "Arial-BoldItalicMT"},
    {"ArialRoundedMTBold", "ArialRoundedMTBold"},
    {"CourierNew", "CourierNewPSMT"},
    {"CourierNewBold", "CourierNewPS-BoldMT"},
    {"CourierNewItalic", "CourierNewPS-ItalicMT"},
    {"CourierNewBoldItalic", "CourierNewPS-BoldItalicMT"},
    {"Georgia", "Georgia"},
    {"GeorgiaBold", "Georgia-Bold"},
    {"GeorgiaItalic", "Georgia-Italic"},
    {"GeorgiaBoldItalic", "Georgia-BoldItalic"},
    {"TimesNewRoman", "TimesNewRomanPSMT"},
    {"TimesNewRomanBold", "TimesNewRomanPS-BoldMT"},
    {"TimesNewRomanItalic", "TimesNewRomanPS-ItalicMT"},
    {"TimesNewRomanBoldItalic", "TimesNewRomanPS-BoldItalicMT"},
    {"TrebuchetMS", "TrebuchetMS"},
    {"TrebuchetMSBold", "TrebuchetMS-Bold"},
    {"TrebuchetMSItalic", "TrebuchetMS-Italic"},
    {"TrebuchetMSBoldItalic", "Trebuchet-BoldItalic"},
    {"Verdana", "Verdana"},
    {"VerdanaBold", "Verdana-Bold"},
    {"VerdanaItalic", "Verdana-Italic"},
    {"VerdanaBoldItalic", "Verdana-BoldItalic"},
    {"_H_Helvetica", "Helvetica"},
    {"_H_HelveticaNeue", "HelveticaNeue"},
    {"_H_Courier", "Courier"},
    {"_H_Futura", "Futura-Medium"},
    {"_H_AmericanTypewriter", "AmericanTypewriter"},
    {"_H_Baskerville", "Baskerville"},
    {"_H_ChalkboardSE", "ChalkboardSE-Regular"},
    {"_H_Cochin", "Cochin"},
    {"_H_MarkerFeltThin", "MarkerFelt-Thin"},
    {"_H_MarkerFeltWide", "MarkerFelt-Wide"},
    {"_H_Noteworthy", "Noteworthy-Light"},
    {"_H_Palatino", "Palatino-Roman"},
};

bool FontHasTable(CTFontRef font, CTFontTableTag tag) {
    CFDataRef table = CTFontCopyTable(font, tag, kCTFontTableOptionNoOptions);
    const bool present = table && CFDataGetLength(table) > 0;
    if(table) CFRelease(table);
    return present;
}

/* The file of exactly this font, or "". CoreText answers for a font it does
 * not have with another one (Heiti with PingFang), and newer Apple fonts keep
 * their outlines in tables FreeType cannot read. */
std::string FontFile(const char *postScript) {
    std::string result;
    CFStringRef name = CFStringCreateWithCString(
        kCFAllocatorDefault, postScript, kCFStringEncodingUTF8);
    if(!name) return result;
    CTFontRef font = CTFontCreateWithName(name, 12, nullptr);
    CFStringRef actual = font ? CTFontCopyPostScriptName(font) : nullptr;
    if(actual && CFEqual(actual, name) &&
            (FontHasTable(font, kCTFontTableGlyf) ||
             FontHasTable(font, kCTFontTableCFF))) {
        CFTypeRef url = CTFontCopyAttribute(font, kCTFontURLAttribute);
        char path[PATH_MAX];
        if(url && CFGetTypeID(url) == CFURLGetTypeID() &&
                CFURLGetFileSystemRepresentation((CFURLRef)url, true,
                    reinterpret_cast<UInt8 *>(path), sizeof(path)) &&
                access(path, R_OK) == 0) result = path;
        if(url) CFRelease(url);
    }
    if(actual) CFRelease(actual);
    if(font) CFRelease(font);
    CFRelease(name);
    return result;
}

std::string BuildLegacyFontFolder() {
    const char *enabled = getenv("LC32_LEGACY_FONT_FOLDER");
    if(enabled && !strcmp(enabled, "0")) return "";
    @autoreleasepool {
        const char *temporary =
            NSTemporaryDirectory().stringByStandardizingPath
                .fileSystemRepresentation;
        if(!temporary || temporary[0] != '/') return "";
        const std::string folder = std::string(temporary) + "/.lc32-fonts";
        // Only a folder of our own is emptied below, not one a link leads to.
        struct stat existing;
        if((mkdir(folder.c_str(), 0755) != 0 && errno != EEXIST) ||
                lstat(folder.c_str(), &existing) != 0 ||
                !S_ISDIR(existing.st_mode)) return "";
        /* Links from an earlier run: a system update can have moved, renamed
         * or dropped the fonts they name. */
        if(DIR *directory = opendir(folder.c_str())) {
            while(const dirent *entry = readdir(directory)) {
                if(entry->d_type == DT_LNK)
                    unlink((folder + "/" + entry->d_name).c_str());
            }
            closedir(directory);
        }
        int count = 0;
        for(const LegacyFont &font : LegacyFonts) {
            std::string file = FontFile(font.postScript);
            if(file.empty() && font.substitute)
                file = FontFile(font.substitute);
            const size_t dot = file.rfind('.');
            if(file.empty() || dot == std::string::npos ||
                    file.find('/', dot) != std::string::npos) continue;
            const std::string link =
                folder + "/" + font.file + file.substr(dot);
            if(symlink(file.c_str(), link.c_str()) == 0) ++count;
        }
        fprintf(stderr, "LC32: guest lists the pre-iOS-8 font folder; %d of "
            "%zu fonts available\n", count,
            sizeof(LegacyFonts) / sizeof(LegacyFonts[0]));
        return count ? folder : "";
    }
}

} // namespace

/* filesystem.cpp: the host folder standing in for the guest's
 * /System/Library/Fonts/Cache, or NULL. Any guest thread. */
extern "C" const char *LC32LegacyFontFolder(void) {
    static const std::string folder = BuildLegacyFontFolder();
    return folder.empty() ? nullptr : folder.c_str();
}

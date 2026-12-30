// JSON as the bridge reads and writes it (NSJSONSerialization underneath): what the program sends is read with these
// forgiving getters (a missing or mistyped field is its default, as android/…/net/Json.java's str/num/bool), and what
// the bridge answers is written in one line, slashes unescaped.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// `obj` as one line of JSON ("" where it cannot be: never thrown). A top-level string or number is allowed.
NSString *KozoJsonString(id obj);
/// The value of a JSON text, or nil where it is not one. A top-level string or number is allowed.
id _Nullable KozoJsonParse(NSString *_Nullable text);
/// Strict UTF-8, retaining a leading BOM.
NSString *_Nullable KozoUTF8(NSData *_Nullable data);
/// The UTF-8 text of `data` (bytes that are not UTF-8 read as U+FFFD, as Java's `new String(…, UTF_8)`).
NSString *KozoText(NSData *_Nullable data);

NSString *KozoStr(id _Nullable obj, NSString *key);
long long KozoNum(id _Nullable obj, NSString *key, long long fallback);
BOOL KozoBool(id _Nullable obj, NSString *key);
NSArray *KozoList(id _Nullable obj, NSString *key);

NS_ASSUME_NONNULL_END

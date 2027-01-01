#import "KozoLocalStore.h"

#import <CommonCrypto/CommonDigest.h>
#include <sqlite3.h>

#import "KozoJson.h"
#import "KozoReplicaArchive.h"
#import "KozoServerUrl.h"

/// A document's file: what it is on the first line, its texts on the second.
@interface KozoRec : NSObject
@property(nonatomic, copy) NSString *key, *head, *body;
@property(nonatomic) long long seq, updated;
@property(nonatomic) BOOL dirty, deleted;
@end

@implementation KozoRec
- (instancetype)init {
  if ((self = [super init])) {
    _key = @"";
    _head = @"";
    _body = @"";
  }
  return self;
}
+ (instancetype)of:(id)v {
  KozoRec *r = [KozoRec new];
  r.key = KozoStr(v, @"key");
  r.seq = KozoNum(v, @"seq", 0);
  r.dirty = KozoBool(v, @"dirty");
  r.updated = KozoNum(v, @"updated", 0);
  r.head = KozoStr(v, @"head");
  r.body = KozoStr(v, @"body");
  return r;
}
- (NSDictionary *)headFields {
  return @{@"key" : self.key, @"seq" : @(self.seq), @"dirty" : @(self.dirty), @"updated" : @(self.updated), @"head" : self.head};
}
- (NSDictionary *)json:(BOOL)whole {
  NSMutableDictionary *d = [self.headFields mutableCopy];
  d[@"body"] = whole ? self.body : @"";
  return d;
}
@end

// SQLite reports failure by exception within this file so a single rollback covers every step.
static void check_sql(sqlite3 *db, int code) {
  if (code == SQLITE_OK || code == SQLITE_DONE || code == SQLITE_ROW) return;
  NSString *reason = db ? @(sqlite3_errmsg(db)) : @(sqlite3_errstr(code));
  int primary = code & 0xff;
  @throw [NSException exceptionWithName:(primary == SQLITE_FULL ? @"quota" : @"storage") reason:reason
                                userInfo:@{@"sqlite_code" : @(primary)}];
}

static BOOL sqlite_corruption(int code) {
  return code == SQLITE_CORRUPT || code == SQLITE_NOTADB;
}

static void close_database(sqlite3 *db, BOOL preserveWAL) {
  if (!db) return;
  if (preserveWAL) sqlite3_db_config(db, SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, 1, NULL);
  sqlite3_close_v2(db);
}

typedef void (^ReadRow)(sqlite3_stmt *);

static void query(sqlite3 *db, const char *sql, NSArray *bindings, ReadRow row) {
  sqlite3_stmt *stmt = NULL;
  check_sql(db, sqlite3_prepare_v2(db, sql, -1, &stmt, NULL));
  @try {
    for (NSUInteger i = 0; i < bindings.count; i++) {
      id value = bindings[i];
      int column = (int)i + 1;
      if ([value isKindOfClass:NSString.class]) {
        NSData *data = [value dataUsingEncoding:NSUTF8StringEncoding];
        check_sql(db, sqlite3_bind_text64(stmt, column, data.length ? data.bytes : "", data.length, SQLITE_TRANSIENT, SQLITE_UTF8));
      } else {
        check_sql(db, sqlite3_bind_int64(stmt, column, [value longLongValue]));
      }
    }
    for (;;) {
      int result = sqlite3_step(stmt);
      if (result == SQLITE_DONE) break;
      check_sql(db, result);
      if (row) row(stmt);
    }
  } @finally {
    sqlite3_finalize(stmt);
  }
}

static NSString *text_at(sqlite3_stmt *row, int column) {
  const void *bytes = sqlite3_column_text(row, column);
  int length = sqlite3_column_bytes(row, column);
  if (!length) return @"";
  return KozoUTF8([NSData dataWithBytesNoCopy:(void *)bytes length:(NSUInteger)length freeWhenDone:NO]) ?: @"";
}

static KozoRec *record_at(sqlite3_stmt *row) {
  KozoRec *r = [KozoRec new];
  r.key = text_at(row, 0);
  r.seq = sqlite3_column_int64(row, 1);
  r.deleted = sqlite3_column_int(row, 2) != 0;
  r.dirty = sqlite3_column_int(row, 3) != 0;
  r.updated = sqlite3_column_int64(row, 4);
  r.head = text_at(row, 5);
  r.body = text_at(row, 6);
  return r;
}

static void invalid(NSString *reason) {
  @throw [NSException exceptionWithName:@"storage" reason:reason userInfo:nil];
}

static BOOL sync_key(NSString *owner, NSString *key) {
  if (key.length <= owner.length + 1) return NO;
  NSRange rest = NSMakeRange(owner.length + 1, key.length - owner.length - 1);
  NSRange separator = [key rangeOfString:@"/" options:0 range:rest];
  return separator.location != NSNotFound && [[key substringFromIndex:NSMaxRange(separator)] hasPrefix:@"%00sync%2F"];
}

@implementation KozoLocalStore {
  NSString *_root;
  sqlite3 *_db;
}

- (instancetype)initWithRoot:(NSString *)root {
  if ((self = [super init])) _root = [root copy];
  return self;
}

- (void)dealloc {
  close_database(_db, NO);
}

- (NSString *)databasePath {
  return [_root stringByAppendingPathComponent:@"copy.sqlite3"];
}

- (void)discardOldJournalPins {
  NSFileManager *fm = NSFileManager.defaultManager;
  NSString *prefix = @"copy.sqlite3-journal.opening-";
  for (NSString *name in [fm contentsOfDirectoryAtPath:_root error:NULL]) {
    if ([name hasPrefix:prefix] && [[NSUUID alloc] initWithUUIDString:[name substringFromIndex:prefix.length]]) {
      [fm removeItemAtPath:[_root stringByAppendingPathComponent:name] error:NULL];
    }
  }
}

// SQLite may unlink the rollback journal during recovery or close. Keep its inode
// until the result is known so it can join the rest of a corrupt database.
- (NSString *)pinJournal {
  NSFileManager *fm = NSFileManager.defaultManager;
  NSString *journal = [self.databasePath stringByAppendingString:@"-journal"];
  if (![fm fileExistsAtPath:journal]) return nil;
  NSString *pin = [journal stringByAppendingFormat:@".opening-%@", NSUUID.UUID.UUIDString];
  return [fm linkItemAtPath:journal toPath:pin error:NULL] ? pin : nil;
}

- (void)releaseJournal:(NSString *)pin preserve:(BOOL)preserve {
  if (!pin) return;
  NSFileManager *fm = NSFileManager.defaultManager;
  NSString *journal = [self.databasePath stringByAppendingString:@"-journal"];
  if (preserve && ![fm fileExistsAtPath:journal]) {
    [fm moveItemAtPath:pin toPath:journal error:NULL];
  } else {
    [fm removeItemAtPath:pin error:NULL];
  }
}

- (NSString *)quarantineDatabase {
  NSFileManager *fm = NSFileManager.defaultManager;
  NSString *path = self.databasePath;
  // Move the main file last so an incomplete quarantine cannot open a fresh DB alongside old sidecars.
  NSArray<NSString *> *suffixes = @[@"-journal", @"-wal", @"-shm", @""];
  long long stamp = (long long)(NSDate.date.timeIntervalSince1970 * 1000.0);
  NSString *destination;
  BOOL occupied;
  do {
    destination = [path stringByAppendingFormat:@".corrupt-%lld", stamp++];
    occupied = NO;
    for (NSString *suffix in suffixes) {
      if ([fm fileExistsAtPath:[destination stringByAppendingString:suffix]]) occupied = YES;
    }
  } while (occupied);

  NSMutableArray<NSString *> *moved = [NSMutableArray new];
  for (NSString *suffix in suffixes) {
    NSString *file = [path stringByAppendingString:suffix];
    if (![fm fileExistsAtPath:file]) continue;
    NSError *error;
    if (![fm moveItemAtPath:file toPath:[destination stringByAppendingString:suffix] error:&error]) {
      for (NSString *prior in moved.reverseObjectEnumerator) {
        [fm moveItemAtPath:[destination stringByAppendingString:prior] toPath:[path stringByAppendingString:prior] error:NULL];
      }
      return error.localizedDescription;
    }
    [moved addObject:suffix];
  }
  return nil;
}

- (void)openDatabase {
  if (_db) return;
  if (!_root) invalid(@"no store");
  NSError *error = nil;
  if (![NSFileManager.defaultManager createDirectoryAtPath:_root withIntermediateDirectories:YES attributes:nil error:&error]) {
    invalid(error.localizedDescription);
  }
  [self discardOldJournalPins];
  sqlite3 *db = NULL;
  NSString *path = self.databasePath;
  NSString *journal = [self pinJournal];
  BOOL corrupt = NO;
  @try {
    int code = sqlite3_open_v2(path.fileSystemRepresentation, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, NULL);
    check_sql(db, code);
    check_sql(db, sqlite3_busy_timeout(db, 2500));
    query(db, "PRAGMA synchronous=FULL", @[], nil);
    query(db, "PRAGMA fullfsync=ON", @[], nil);
    query(db, "CREATE TABLE IF NOT EXISTS owners(owner TEXT PRIMARY KEY, seq INTEGER NOT NULL)", @[], nil);
    query(db, "CREATE TABLE IF NOT EXISTS docs(owner TEXT NOT NULL, key TEXT NOT NULL, seq INTEGER NOT NULL, deleted INTEGER NOT NULL, dirty INTEGER NOT NULL, updated INTEGER NOT NULL, head TEXT NOT NULL, body TEXT NOT NULL, PRIMARY KEY(owner,key))", @[], nil);
    query(db, "CREATE TABLE IF NOT EXISTS folders(owner TEXT NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL, PRIMARY KEY(owner,key))", @[], nil);
    query(db, "CREATE TABLE IF NOT EXISTS sessions(key TEXT PRIMARY KEY, value TEXT NOT NULL)", @[], nil);
    query(db, "CREATE TABLE IF NOT EXISTS claims(source TEXT NOT NULL, ws TEXT NOT NULL, owner TEXT NOT NULL, seq INTEGER NOT NULL, PRIMARY KEY(source,ws))", @[], nil);
    query(db, "CREATE TABLE IF NOT EXISTS archive_receipts(owner TEXT NOT NULL, ws TEXT NOT NULL, manifest TEXT NOT NULL, version INTEGER NOT NULL, parts INTEGER NOT NULL, committed INTEGER NOT NULL, seqs TEXT NOT NULL, commit_digest TEXT NOT NULL DEFAULT '', PRIMARY KEY(owner,ws,manifest))", @[], nil);
    query(db, "BEGIN IMMEDIATE", @[], nil);
    __block BOOL hasDigest = NO;
    query(db, "PRAGMA table_info(archive_receipts)", @[], ^(sqlite3_stmt *r) {
      if ([text_at(r, 1) isEqual:@"commit_digest"]) hasDigest = YES;
    });
    if (!hasDigest) query(db, "ALTER TABLE archive_receipts ADD COLUMN commit_digest TEXT NOT NULL DEFAULT ''", @[], nil);
    query(db, "COMMIT", @[], nil);
    _db = db;
  } @catch (NSException *e) {
    corrupt = sqlite_corruption([e.userInfo[@"sqlite_code"] intValue]);
    close_database(db, corrupt);
    @throw e;
  } @finally {
    [self releaseJournal:journal preserve:corrupt];
  }
}

- (NSString *)answer:(NSString *)arg {
  @synchronized(self) {
    long long ident = 0;
    @try {
      id c = KozoJsonParse(arg);
      if (![c isKindOfClass:NSDictionary.class]) invalid(@"not a question");
      ident = KozoNum(c, @"id", 0);
      [self openDatabase];
      query(_db, "BEGIN IMMEDIATE", @[], nil);
      NSDictionary *response = [self run:ident question:c];
      query(_db, "COMMIT", @[], nil);
      if (c[@"import"] && KozoBool(response, @"ok")) {
        @try {
          KozoDiscardRecords(KozoImportDirectory(_root, KozoStr(c, @"owner"), KozoStr(c, @"ws"), KozoStr(c[@"import"], @"manifest")));
        } @catch (NSException *) {
          // The SQLite commit already succeeded; never fail the receipt over best-effort staging cleanup.
        }
      }
      return KozoJsonString(response);
    } @catch (NSException *e) {
      int code = [e.userInfo[@"sqlite_code"] intValue];
      BOOL corrupt = sqlite_corruption(code);
      NSString *detail = e.reason ?: @"";
      if (corrupt || code == SQLITE_IOERR) {
        NSString *journal = corrupt && _db ? [self pinJournal] : nil;
        close_database(_db, corrupt);
        _db = NULL;
        [self releaseJournal:journal preserve:corrupt];
      } else if (_db && !sqlite3_get_autocommit(_db)) {
        if (sqlite3_exec(_db, "ROLLBACK", NULL, NULL, NULL) != SQLITE_OK) {
          close_database(_db, NO);
          _db = NULL;
        }
      }
      if (corrupt) {
        NSString *error = [self quarantineDatabase];
        if (error) detail = [detail stringByAppendingFormat:@"; quarantine failed: %@", error];
      }
      return KozoJsonString(@{@"store" : @(ident), @"ok" : @NO, @"error" : e.name, @"detail" : detail});
    }
  }
}

- (NSDictionary *)run:(long long)ident question:(id)c {
  NSString *key = KozoStr(c, @"key"), *owner = KozoStr(c, @"owner"), *op = KozoStr(c, @"op");
  if ([op isEqualToString:@"guest_list"]) return [self guests:ident owner:owner];
  if ([op isEqualToString:@"guest_prepare"] || [op isEqualToString:@"guest_publish"]) return [self claim:ident owner:owner question:c];
  if ([op isEqualToString:@"session"]) {
    __block NSString *v = nil;
    query(_db, "SELECT value FROM sessions WHERE key=?", @[key], ^(sqlite3_stmt *r) { v = text_at(r, 0); });
    if (!v) {
      NSString *f = [[_root stringByAppendingPathComponent:@"session"] stringByAppendingPathComponent:[KozoLocalStore name:key]];
      v = [self read:f];
    }
    return @{@"store" : @(ident), @"ok" : @YES, @"value" : v ?: @""};
  }
  if ([op isEqualToString:@"keep_session"]) {
    query(_db, "INSERT OR REPLACE INTO sessions VALUES(?,?)", @[key, KozoStr(c, @"value")], nil);
  } else if ([op isEqualToString:@"open"]) {
    [self migrate:owner];
    return [self open:ident owner:owner workspace:KozoStr(c, @"ws") omit:KozoList(c, @"omit")];
  } else if ([op isEqualToString:@"get"]) {
    owner = [KozoLocalStore recordOwner:key];
    [self migrate:owner];
    KozoRec *r = [self claimed:owner key:key] ? nil : [self load:key owner:owner];
    long long expected = KozoNum(c, @"seq", -1);
    if (expected >= 0 && r.seq != expected) return @{@"store" : @(ident), @"ok" : @NO, @"error" : @"view_changed"};
    return @{@"store" : @(ident), @"ok" : @YES, @"doc" : r && !r.deleted ? [r json:YES] : NSNull.null};
  } else if ([op isEqualToString:@"workspace_version"]) {
    NSString *manifest = KozoStr(c, @"manifest");
    if (manifest.length) {
      __block BOOL committed = NO;
      query(_db, "SELECT 1 FROM archive_receipts WHERE owner=? AND ws=? AND manifest=?", @[owner, KozoStr(c, @"ws"), manifest],
            ^(sqlite3_stmt *r) { committed = YES; });
      return @{@"store" : @(ident), @"ok" : @YES, @"archive_committed" : @(committed)};
    }
    return @{@"store" : @(ident), @"ok" : @YES, @"workspace_version" : @([self workspaceVersion:owner ws:KozoStr(c, @"ws")])};
  } else if ([op isEqualToString:@"commit"]) {
    if (![c[@"put"] isKindOfClass:NSArray.class] || ![c[@"del"] isKindOfClass:NSArray.class]) invalid(@"invalid changes");
    if (c[@"import"]) return [self commitArchive:ident request:c];
    return [self commit:ident puts:c[@"put"] dels:c[@"del"]];
  } else {
    invalid(@"unknown store operation");
  }
  return @{@"store" : @(ident), @"ok" : @YES};
}

static NSString *space_of(NSString *owner, NSString *key);

- (NSDictionary *)open:(long long)ident owner:(NSString *)owner workspace:(NSString *)ws omit:(NSArray *)omit {
  NSMutableArray *docs = [NSMutableArray new], *folders = [NSMutableArray new];
  NSSet *excluded = [NSSet setWithArray:omit];
  NSString *prefix = [owner stringByAppendingString:@"/"];
  if (ws.length) prefix = [prefix stringByAppendingFormat:@"%@/", [KozoPaths encode:ws]];
  NSString *upper = [[prefix substringToIndex:prefix.length - 1] stringByAppendingString:@"0"];
  const char *sql = "SELECT key,seq,deleted,dirty,updated,head,CASE "
      "WHEN substr(key,instr(substr(key,length(?) + 2),'/') + length(?) + 2,10) = '%00sync%2F' "
      "THEN CASE WHEN substr(key,-15)='%00sync%2Fspace' THEN body ELSE '' END "
      "WHEN dirty=1 THEN body ELSE '' END FROM docs WHERE owner=? AND deleted=0 AND key>=? AND key<? ORDER BY key";
  query(_db, sql, @[owner, owner, owner, prefix, upper], ^(sqlite3_stmt *r) {
    NSString *key = text_at(r, 0);
    if (![excluded containsObject:space_of(owner, key)] && ![self claimed:owner key:key]) [docs addObject:[record_at(r) json:YES]];
  });
  query(_db, "SELECT key,value FROM folders WHERE owner=? AND key>=? AND key<? ORDER BY key", @[owner, prefix, upper], ^(sqlite3_stmt *r) {
    NSString *key = text_at(r, 0);
    if (![excluded containsObject:space_of(owner, key)]) [folders addObject:@{@"key" : key, @"value" : text_at(r, 1)}];
  });
  return @{@"store" : @(ident), @"ok" : @YES, @"docs" : docs, @"folders" : folders};
}

- (long long)workspaceVersion:(NSString *)owner ws:(NSString *)ws {
  if (!ws.length) invalid(@"invalid workspace");
  [self migrate:owner];
  NSString *space = [NSString stringWithFormat:@"%@/%@", owner, [KozoPaths encode:ws]];
  __block long long version = 0;
  query(_db, "SELECT COALESCE(MAX(seq),0) FROM docs WHERE owner=? AND key>=? AND key<?",
        @[owner, [space stringByAppendingString:@"/"], [space stringByAppendingString:@"0"]], ^(sqlite3_stmt *r) {
    version = sqlite3_column_int64(r, 0);
  });
  return version;
}

static NSArray *import_records(NSString *directory, long long part) {
  NSString *path = [directory stringByAppendingPathComponent:[NSString stringWithFormat:@"part-%lld", part]];
  NSData *bytes = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:NULL];
  id records = KozoJsonParse(KozoUTF8(bytes));
  if (![records isKindOfClass:NSArray.class]) invalid(@"invalid_archive_part");
  return records;
}

static NSString *direct_digest(NSArray *puts, NSArray *deletes) {
  CC_SHA256_CTX ctx;
  CC_SHA256_Init(&ctx);
  NSArray<NSArray *> *changes = @[puts, deletes];
  for (NSUInteger index = 0; index < changes.count; index++) {
    NSArray *rows = changes[index];
    BOOL removing = index == 1;
    uint8_t kind = removing ? 'D' : 'P';
    for (id row in rows) {
      @autoreleasepool {
        NSString *key = KozoStr(row, @"key");
        NSNumber *seq = @(KozoNum(row, @"seq", -1));
        NSArray *fields = removing ? @[key, seq, KozoStr(row, @"to")] :
            @[key, seq, @(KozoBool(row, @"dirty")), @(KozoNum(row, @"updated", 0)), KozoStr(row, @"head"), KozoStr(row, @"body")];
        NSData *bytes = [KozoJsonString(fields) dataUsingEncoding:NSUTF8StringEncoding];
        CC_SHA256_Update(&ctx, &kind, 1);
        CC_SHA256_Update(&ctx, bytes.bytes, (CC_LONG)bytes.length);
      }
    }
  }
  uint8_t digest[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256_Final(digest, &ctx);
  NSMutableString *hex = [NSMutableString stringWithCapacity:64];
  for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
  return hex;
}

- (BOOL)matchesLegacyReceipt:(NSArray *)seqs owner:(NSString *)owner ws:(NSString *)ws version:(long long)version
                        puts:(NSArray *)puts dels:(NSArray *)dels {
  if (![seqs isKindOfClass:NSArray.class] || dels.count || seqs.count != puts.count) return NO;
  NSString *prefix = [NSString stringWithFormat:@"%@/%@/", owner, [KozoPaths encode:ws]];
  for (NSUInteger i = 0; i < puts.count; i++) {
    @autoreleasepool {
      id put = puts[i];
      NSString *key = KozoStr(put, @"key");
      long long expected = KozoNum(put, @"seq", -1);
      if (![key hasPrefix:prefix] || !sync_key(owner, key) || expected < 0 || expected > version) return NO;
      KozoRec *r = [self load:key owner:owner];
      if (![seqs[i] isKindOfClass:NSNumber.class] || !r || r.deleted || r.seq != [seqs[i] longLongValue] ||
          r.dirty != KozoBool(put, @"dirty") || r.updated != KozoNum(put, @"updated", 0) ||
          ![r.head isEqual:KozoStr(put, @"head")] || ![r.body isEqual:KozoStr(put, @"body")]) return NO;
    }
  }
  return YES;
}

- (NSDictionary *)commitArchive:(long long)ident request:(NSDictionary *)q {
  NSString *owner = KozoStr(q, @"owner"), *ws = KozoStr(q, @"ws");
  id archive = q[@"import"];
  NSString *manifest = KozoStr(archive, @"manifest");
  long long version = KozoNum(archive, @"workspace_version", -1), parts = KozoNum(archive, @"parts", -1);
  if (!ws.length || parts < 0 || parts >= INT_MAX || version < 0) invalid(@"invalid_archive");
  NSString *dir = KozoImportDirectory(_root, owner, ws, manifest);
  NSString *digest = direct_digest(q[@"put"], q[@"del"]);
  __block NSDictionary *receipt;
  query(_db, "SELECT version,parts,committed,seqs,commit_digest FROM archive_receipts WHERE owner=? AND ws=? AND manifest=?",
        @[owner, ws, manifest], ^(sqlite3_stmt *r) {
    if (sqlite3_column_int64(r, 0) != version || sqlite3_column_int64(r, 1) != parts) invalid(@"archive_part_conflict");
    NSString *original = text_at(r, 4);
    NSArray *seqs = KozoJsonParse(text_at(r, 3));
    BOOL same = original.length ? [original isEqual:digest] :
        [self matchesLegacyReceipt:seqs owner:owner ws:ws version:version puts:q[@"put"] dels:q[@"del"]];
    if (!same) {
      receipt = @{@"store" : @(ident), @"ok" : @NO, @"error" : @"archive_commit_conflict"};
      return;
    }
    receipt = @{@"store" : @(ident), @"ok" : @YES, @"seqs" : seqs,
        @"import" : @{@"manifest" : manifest, @"workspace_version" : @(sqlite3_column_int64(r, 2))}};
  });
  if (receipt) return receipt;
  id frozen = KozoFrozenImport(dir);
  if (!frozen) invalid(@"missing_archive");
  if (!KozoImportGeneration(frozen, KozoStr(q, @"generation"))) return @{@"store" : @(ident), @"ok" : @NO, @"error" : @"locked"};
  if (KozoNum(frozen, @"workspace_version", -1) != version || [self workspaceVersion:owner ws:ws] != version ||
      (KozoBool(frozen, @"restore") && version != 0)) {
    return @{@"store" : @(ident), @"ok" : @NO, @"error" : @"view_changed"};
  }
  NSFileManager *fm = NSFileManager.defaultManager;
  if (![fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"ready"]] ||
      [fm fileExistsAtPath:[dir stringByAppendingPathComponent:[NSString stringWithFormat:@"part-%lld", parts]]]) invalid(@"invalid_archive_parts");

  NSMutableArray *clash = [NSMutableArray new], *seqs = [NSMutableArray new];
  NSMutableSet *owners = [NSMutableSet new], *keys = [NSMutableSet new];
  NSMutableDictionary *changed = [NSMutableDictionary new];
  NSString *prefix = [NSString stringWithFormat:@"%@/%@/", owner, [KozoPaths encode:ws]];
  for (NSArray *changes in @[q[@"put"], q[@"del"]]) {
    [self validateChanges:changes keys:keys owners:owners clash:clash prefix:prefix];
  }
  for (long long part = 0; part < parts; part++) {
    @autoreleasepool { [self validateChanges:import_records(dir, part) keys:keys owners:owners clash:clash prefix:prefix]; }
  }
  if (clash.count) return @{@"store" : @(ident), @"ok" : @NO, @"clash" : clash};

  [self writeChanges:q[@"put"] dels:q[@"del"] seqs:seqs changed:changed];
  for (long long part = 0; part < parts; part++) {
    @autoreleasepool { [self writeChanges:import_records(dir, part) dels:@[] seqs:nil changed:changed]; }
  }
  long long committed = [self workspaceVersion:owner ws:ws];
  if (committed <= 0) invalid(@"empty_archive");
  query(_db, "INSERT INTO archive_receipts(owner,ws,manifest,version,parts,committed,seqs,commit_digest) VALUES(?,?,?,?,?,?,?,?)",
        @[owner, ws, manifest, @(version), @(parts), @(committed), KozoJsonString(seqs), digest], nil);
  return @{@"store" : @(ident), @"ok" : @YES, @"seqs" : seqs, @"changes" : changed.allValues,
      @"import" : @{@"manifest" : manifest, @"workspace_version" : @(committed)}};
}

- (NSDictionary *)commit:(long long)ident puts:(NSArray *)puts dels:(NSArray *)dels {
  NSMutableArray *clash = [NSMutableArray new], *seqs = [NSMutableArray new];
  NSMutableDictionary *changed = [NSMutableDictionary new];
  NSMutableSet *owners = [NSMutableSet new], *keys = [NSMutableSet new];
  for (NSArray *changes in @[puts, dels]) {
    [self validateChanges:changes keys:keys owners:owners clash:clash prefix:@""];
  }
  if (clash.count) return @{@"store" : @(ident), @"ok" : @NO, @"clash" : clash};
  [self writeChanges:puts dels:dels seqs:seqs changed:changed];
  return @{@"store" : @(ident), @"ok" : @YES, @"seqs" : seqs, @"changes" : changed.allValues};
}

- (void)validateChanges:(NSArray *)changes keys:(NSMutableSet *)keys owners:(NSMutableSet *)owners
                 clash:(NSMutableArray *)clash prefix:(NSString *)prefix {
  for (id p in changes) {
    NSString *key = KozoStr(p, @"key");
    NSString *owner = [KozoLocalStore recordOwner:key];
    if (prefix.length && (![key hasPrefix:prefix] || !sync_key(owner, key))) invalid(@"invalid archive record");
    if ([keys containsObject:key]) invalid(@"duplicate key");
    [keys addObject:key];
    if (![owners containsObject:owner]) {
      [self migrate:owner];
      [owners addObject:owner];
    }
    if ([self claimed:owner key:key]) invalid(@"workspace_claimed");
    __block long long seq = 0;
    query(_db, "SELECT seq FROM docs WHERE owner=? AND key=?", @[owner, key], ^(sqlite3_stmt *r) { seq = sqlite3_column_int64(r, 0); });
    if (seq != KozoNum(p, @"seq", -1)) {
      KozoRec *r = [self load:key owner:owner];
      if (!r) {
        r = [KozoRec new];
        r.key = key;
      }
      [clash addObject:[r json:YES]];
    }
  }
}

- (void)writeChanges:(NSArray *)puts dels:(NSArray *)dels seqs:(NSMutableArray *)seqs changed:(NSMutableDictionary *)changed {
  for (id p in puts) {
    KozoRec *r = [KozoRec of:p];
    NSString *owner = [KozoLocalStore recordOwner:r.key];
    r.seq = [self next:owner];
    [self put:r owner:owner];
    [seqs addObject:@(r.seq)];
    [self changed:changed owner:owner key:r.key seq:r.seq];
  }
  for (id d in dels) {
    NSString *key = KozoStr(d, @"key"), *owner = [KozoLocalStore recordOwner:key];
    long long seq = [self tombstone:key owner:owner];
    [self changed:changed owner:owner key:key seq:seq];
  }
}

- (long long)tombstone:(NSString *)key owner:(NSString *)owner {
  KozoRec *r = [KozoRec new];
  r.key = key;
  r.seq = [self next:owner];
  r.deleted = YES;
  [self put:r owner:owner];
  return r.seq;
}

- (void)put:(KozoRec *)r owner:(NSString *)owner {
  query(_db, "INSERT OR REPLACE INTO docs VALUES(?,?,?,?,?,?,?,?)",
        @[owner, r.key, @(r.seq), @(r.deleted), @(r.dirty), @(r.updated), r.head, r.body], nil);
}

static NSString *guest_owner(NSString *owner) {
  NSRange slash = [owner rangeOfString:@"/"];
  if (slash.location == NSNotFound || slash.location == 0 || [owner hasSuffix:@"/local"]) invalid(@"invalid_claimant");
  return [[owner substringToIndex:slash.location] stringByAppendingString:@"/local"];
}

static NSString *space_of(NSString *owner, NSString *key) {
  NSUInteger start = owner.length + 1;
  if (start >= key.length) return @"";
  NSRange rest = NSMakeRange(start, key.length - start);
  NSRange end = [key rangeOfString:@"/" options:0 range:rest];
  return end.location == NSNotFound ? @"" : [key substringWithRange:NSMakeRange(start, end.location - start)];
}

- (void)changed:(NSMutableDictionary *)changes owner:(NSString *)owner key:(NSString *)key seq:(long long)seq {
  if (!sync_key(owner, key)) return;
  NSString *ws = space_of(owner, key);
  changes[[NSString stringWithFormat:@"%@/%@", owner, ws]] = @{@"owner" : owner, @"ws" : ws, @"seq" : @(seq)};
}

static BOOL unbound(id value) {
  return [value isKindOfClass:NSDictionary.class] && !KozoStr(value, @"server_id").length && KozoNum(value, @"batch_id", 0) == 0;
}

- (BOOL)exists:(const char *)sql values:(NSArray *)values {
  __block BOOL exists = NO;
  query(_db, sql, values, ^(sqlite3_stmt *r) { exists = YES; });
  return exists;
}

- (BOOL)claimed:(NSString *)owner key:(NSString *)key {
  return [owner hasSuffix:@"/local"] && [self exists:"SELECT 1 FROM claims WHERE source=? AND ws=?" values:@[owner, space_of(owner, key)]];
}

- (NSDictionary *)guests:(long long)ident owner:(NSString *)owner {
  NSString *source = guest_owner(owner);
  [self migrate:source];
  NSMutableArray *guests = [NSMutableArray new];
  query(_db, "SELECT key,seq,body FROM docs WHERE owner=? AND deleted=0 AND substr(key,-16)='/%00sync%2Fspace'", @[source],
        ^(sqlite3_stmt *row) {
    NSString *key = text_at(row, 0);
    if ([self claimed:source key:key]) return;
    id space = KozoJsonParse(text_at(row, 2));
    if (unbound(space)) [guests addObject:@{@"ws" : space_of(source, key), @"name" : KozoStr(space, @"name"),
                                          @"seq" : @(sqlite3_column_int64(row, 1))}];
  });
  return @{@"store" : @(ident), @"ok" : @YES, @"guests" : guests};
}

- (NSDictionary *)claim:(long long)ident owner:(NSString *)owner question:(id)q {
  NSString *source = guest_owner(owner), *ws = KozoStr(q, @"ws");
  long long selected = KozoNum(q, @"seq", -1);
  if ([ws rangeOfString:@"^local_[0-9a-f-]{36}$" options:NSRegularExpressionSearch].location == NSNotFound || selected <= 0) {
    invalid(@"invalid_guest_workspace");
  }
  __block BOOL done = NO;
  query(_db, "SELECT owner,seq FROM claims WHERE source=? AND ws=?", @[source, ws], ^(sqlite3_stmt *row) {
    if (![text_at(row, 0) isEqualToString:owner] || sqlite3_column_int64(row, 1) != selected) invalid(@"workspace_claimed");
    done = YES;
  });
  if (done) return @{@"store" : @(ident), @"ok" : @YES, @"ws" : ws, @"claimed" : @YES};
  [self migrate:source];
  [self migrate:owner];
  NSString *localPrefix = [NSString stringWithFormat:@"%@/%@/", source, ws];
  NSString *targetPrefix = [NSString stringWithFormat:@"%@/%@/", owner, ws];
  KozoRec *space = [self load:[localPrefix stringByAppendingString:@"%00sync%2Fspace"] owner:source];
  if (!space || space.deleted || space.seq != selected || !unbound(KozoJsonParse(space.body))) invalid(@"guest_changed");
  if ([self exists:"SELECT 1 FROM docs WHERE owner=? AND substr(key,1,length(?))=? LIMIT 1"
            values:@[owner, targetPrefix, targetPrefix]]) invalid(@"guest_destination_exists");
  if ([self exists:"SELECT 1 FROM docs WHERE owner=? AND substr(key,1,length(?))=? AND instr(key,'/%00sync%2Fbatch')>0 AND deleted=0 LIMIT 1"
            values:@[source, localPrefix, localPrefix]]) invalid(@"guest_in_flight");
  long long proof = [self sequence:source];
  if ([KozoStr(q, @"op") isEqualToString:@"guest_prepare"]) return @{@"store" : @(ident), @"ok" : @YES, @"proof" : @(proof)};
  if (KozoNum(q, @"proof", -1) != proof) invalid(@"guest_changed");
  long long base = [self sequence:owner];
  query(_db, "INSERT INTO docs SELECT ?, ? || substr(key,length(?)+1),seq+?,deleted,dirty,updated,head,body FROM docs WHERE owner=? AND substr(key,1,length(?))=?",
        @[owner, targetPrefix, localPrefix, @(base), source, localPrefix, localPrefix], nil);
  query(_db, "UPDATE owners SET seq=? WHERE owner=?", @[@(base + proof), owner], nil);
  query(_db, "INSERT INTO claims VALUES(?,?,?,?)", @[source, ws, owner, @(selected)], nil);
  return @{@"store" : @(ident), @"ok" : @YES, @"ws" : ws};
}

- (long long)next:(NSString *)owner {
  query(_db, "UPDATE owners SET seq=seq+1 WHERE owner=?", @[owner], nil);
  return [self sequence:owner];
}

- (long long)sequence:(NSString *)owner {
  __block long long seq = 0;
  query(_db, "SELECT seq FROM owners WHERE owner=?", @[owner], ^(sqlite3_stmt *r) { seq = sqlite3_column_int64(r, 0); });
  return seq;
}

- (KozoRec *)load:(NSString *)key owner:(NSString *)owner {
  __block KozoRec *record = nil;
  query(_db, "SELECT key,seq,deleted,dirty,updated,head,body FROM docs WHERE owner=? AND key=?", @[owner, key],
        ^(sqlite3_stmt *r) { record = record_at(r); });
  return record;
}

- (void)putFolder:(NSString *)key owner:(NSString *)owner value:(NSString *)value {
  query(_db, "INSERT OR REPLACE INTO folders VALUES(?,?,?)", @[owner, key, value], nil);
}

+ (NSString *)recordOwner:(NSString *)key {
  NSString *owner = [self ownerOf:key];
  if (!owner.length || [owner isEqualToString:key]) invalid(@"invalid record key");
  return owner;
}

- (void)migrate:(NSString *)owner {
  if (!owner.length) invalid(@"missing owner");
  __block BOOL exists = NO;
  query(_db, "SELECT seq FROM owners WHERE owner=?", @[owner], ^(sqlite3_stmt *r) { exists = YES; });
  if (exists) return;
  NSString *directory = [self docs:owner];
  NSMutableSet<NSString *> *files = [NSMutableSet new];
  for (NSString *name in [self legacyFiles:directory]) {
    NSString *base = [name hasSuffix:@".tmp"] ? name.stringByDeletingPathExtension : name;
    if ([self isLegacyName:base]) [files addObject:base];
  }
  long long seq = 0;
  for (NSString *name in files) {
    @autoreleasepool {
      NSString *f = [directory stringByAppendingPathComponent:name];
      KozoRec *stable = [self whole:f], *temporary = [self whole:[f stringByAppendingString:@".tmp"]];
      if ([self isFile:f] && !stable && !temporary) invalid([@"corrupt v1 document " stringByAppendingString:name]);
      KozoRec *r = temporary && (!stable || stable.seq < temporary.seq) ? temporary : stable;
      if (!r) continue;
      if (![[KozoLocalStore ownerOf:r.key] isEqualToString:owner] || ![[KozoLocalStore name:r.key] isEqualToString:name]) {
        invalid([@"invalid v1 document " stringByAppendingString:name]);
      }
      [self put:r owner:owner];
      seq = MAX(seq, r.seq);
    }
  }
  directory = [self folders:owner];
  for (NSString *name in [self legacyFiles:directory]) {
    if (![self isLegacyName:name]) continue;
    id entry = KozoJsonParse([self read:[directory stringByAppendingPathComponent:name]]);
    NSString *key = KozoStr(entry, @"key");
    if (![[KozoLocalStore ownerOf:key] isEqualToString:owner] || ![[KozoLocalStore name:key] isEqualToString:name]) {
      invalid(@"invalid v1 folder");
    }
    [self putFolder:key owner:owner value:KozoStr(entry, @"value")];
  }
  query(_db, "INSERT INTO owners VALUES(?,?)", @[owner, @(seq)], nil);
}

- (BOOL)isLegacyName:(NSString *)name {
  return name.length == 64 && [name rangeOfCharacterFromSet:
      [[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet]].location == NSNotFound;
}

- (NSArray<NSString *> *)legacyFiles:(NSString *)path {
  NSError *error = nil;
  NSArray *files = [NSFileManager.defaultManager contentsOfDirectoryAtPath:path error:&error];
  if (!files && error.code != NSFileReadNoSuchFileError && error.code != NSFileNoSuchFileError) {
    invalid(error.localizedDescription);
  }
  return files ?: @[];
}

+ (NSString *)ownerOf:(NSString *)key {
  NSRange a = [key rangeOfString:@"/"];
  if (a.location == NSNotFound) return key;
  NSRange b = [key rangeOfString:@"/" options:0 range:NSMakeRange(a.location + 1, key.length - a.location - 1)];
  return b.location == NSNotFound ? key : [key substringToIndex:b.location];
}

+ (NSString *)name:(NSString *)key {
  NSData *d = [key dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
  uint8_t h[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256(d.bytes, (CC_LONG)d.length, h);
  NSMutableString *s = [NSMutableString stringWithCapacity:64];
  for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [s appendFormat:@"%02x", h[i]];
  return s;
}

- (NSString *)docs:(NSString *)owner {
  return [[_root stringByAppendingPathComponent:[KozoLocalStore name:owner]] stringByAppendingPathComponent:@"docs"];
}

- (NSString *)folders:(NSString *)owner {
  return [[_root stringByAppendingPathComponent:[KozoLocalStore name:owner]] stringByAppendingPathComponent:@"folders"];
}

- (BOOL)isFile:(NSString *)f {
  BOOL isDir = NO;
  return [NSFileManager.defaultManager fileExistsAtPath:f isDirectory:&isDir] && !isDir;
}

- (NSString *)read:(NSString *)f {
  NSData *d = [NSData dataWithContentsOfFile:f];
  NSString *text = KozoUTF8(d);
  if (d && !text) invalid(@"invalid legacy UTF-8");
  return text;
}

/// The record, or nil where the file is not a whole one.
- (KozoRec *)whole:(NSString *)f {
  NSString *s = [self read:f];
  if (!s) return nil;
  NSRange nl = [s rangeOfString:@"\n"];
  if (nl.location == NSNotFound || ![s hasSuffix:@"\n"] || s.length == nl.location + 1) return nil;
  id head = KozoJsonParse([s substringToIndex:nl.location]);
  id body = KozoJsonParse([s substringFromIndex:nl.location + 1]);
  if (![head isKindOfClass:NSDictionary.class] || ![body isKindOfClass:NSString.class]) return nil;
  KozoRec *r = [KozoRec of:head];
  if (!r.key.length) return nil;
  r.body = body;
  return r;
}

@end

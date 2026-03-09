// shortcut-maker: Create Apple Shortcuts from the terminal using WorkflowKit
// Usage:
//   shortcut-maker create <spec.json>    Create a shortcut from JSON spec
//   shortcut-maker delete <name>         Delete a shortcut by name
//   shortcut-maker export <name>         Export a shortcut's actions as JSON
//   shortcut-maker list                  List all shortcuts

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>

// ── Database Access ──────────────────────────────────────────────────────────

static id openDatabase(void) {
    Class WFDatabase = NSClassFromString(@"WFDatabase");
    if (!WFDatabase) {
        fprintf(stderr, "error: WorkflowKit not loaded\n");
        return nil;
    }

    NSError *error = nil;
    SEL sel = NSSelectorFromString(@"initWithPersistenceMode:error:");
    NSMethodSignature *sig = [WFDatabase instanceMethodSignatureForSelector:sel];
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    [inv setSelector:sel];
    [inv setTarget:[WFDatabase alloc]];
    [inv retainArguments];
    NSInteger mode = 0;
    [inv setArgument:&mode atIndex:2];
    [inv setArgument:&error atIndex:3];
    [inv invoke];
    __unsafe_unretained id db = nil;
    [inv getReturnValue:&db];

    if (!db) {
        fprintf(stderr, "error: failed to open shortcuts database: %s\n",
                error ? [[error localizedDescription] UTF8String] : "unknown");
    }
    return db;
}

static id createWorkflow(id db) {
    NSError *error = nil;
    SEL sel = NSSelectorFromString(@"createWorkflowWithError:");
    NSMethodSignature *sig = [db methodSignatureForSelector:sel];
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    [inv setSelector:sel];
    [inv setTarget:db];
    [inv retainArguments];
    [inv setArgument:&error atIndex:2];
    [inv invoke];
    __unsafe_unretained id ref = nil;
    [inv getReturnValue:&ref];
    if (!ref) {
        fprintf(stderr, "error: createWorkflow failed: %s\n",
                error ? [[error localizedDescription] UTF8String] : "unknown");
    }
    return ref;
}

// Access the WFCoreDataWorkflow storage for a workflow reference.
// The block receives the storage object which supports KVC and setDeserialized* methods.
// We intentionally skip reading the BOOL return value because it causes SIGTRAP
// in some macOS versions when called via NSInvocation with -fno-objc-arc.
static void accessStorage(id db, id ref, BOOL forWriting, void (^block)(id storage)) {
    SEL sel = NSSelectorFromString(@"accessStorageForDescriptor:forWriting:readingRecordProperties:usingBlock:withError:");
    NSMethodSignature *sig = [db methodSignatureForSelector:sel];
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    [inv setSelector:sel];
    [inv setTarget:db];
    [inv retainArguments];

    NSSet *props = nil;
    NSError *error = nil;
    void (^blockCopy)(id) = [block copy];

    [inv setArgument:&ref atIndex:2];
    [inv setArgument:&forWriting atIndex:3];
    [inv setArgument:&props atIndex:4];
    [inv setArgument:&blockCopy atIndex:5];
    [inv setArgument:&error atIndex:6];
    [inv invoke];
    // Do NOT call getReturnValue: here. The BOOL return + fno-objc-arc triggers SIGTRAP.
}

static id findWorkflow(id db, NSString *name) {
    SEL sel = NSSelectorFromString(@"uniqueVisibleReferenceForWorkflowName:");
    return [db performSelector:sel withObject:name];
}

// ── Create Command ───────────────────────────────────────────────────────────

static int cmdCreate(NSString *specPath) {
    NSError *error = nil;
    NSData *data = [NSData dataWithContentsOfFile:specPath options:0 error:&error];
    if (!data) {
        fprintf(stderr, "error: cannot read %s: %s\n",
                [specPath UTF8String], [[error localizedDescription] UTF8String]);
        return 1;
    }

    NSDictionary *spec = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:&error];
    if (!spec || ![spec isKindOfClass:[NSDictionary class]]) {
        fprintf(stderr, "error: invalid JSON: %s\n",
                [[error localizedDescription] UTF8String]);
        return 1;
    }

    NSString *name = spec[@"name"];
    NSMutableArray *actionDicts = [spec[@"actions"] mutableCopy];
    NSArray *inputTypes = spec[@"inputTypes"];
    NSArray *workflowTypes = spec[@"workflowTypes"];
    BOOL showInShareSheet = [spec[@"showInShareSheet"] boolValue];

    if (!name || name.length == 0) {
        fprintf(stderr, "error: spec must have a 'name' field\n");
        return 1;
    }
    if (!actionDicts || actionDicts.count == 0) {
        fprintf(stderr, "error: spec must have a non-empty 'actions' array\n");
        return 1;
    }

    // Auto-add UUID to each action if missing
    for (NSUInteger i = 0; i < actionDicts.count; i++) {
        NSMutableDictionary *ad = [actionDicts[i] mutableCopy];
        NSMutableDictionary *params = [ad[@"WFWorkflowActionParameters"] mutableCopy] ?: [NSMutableDictionary dictionary];
        if (!params[@"UUID"]) {
            params[@"UUID"] = [[NSUUID UUID] UUIDString];
        }
        ad[@"WFWorkflowActionParameters"] = params;
        actionDicts[i] = ad;
    }

    id db = openDatabase();
    if (!db) return 1;

    id ref = createWorkflow(db);
    if (!ref) return 1;

    __block BOOL ok = NO;
    __block NSString *errMsg = nil;
    NSInteger actionCount = (NSInteger)actionDicts.count;

    accessStorage(db, ref, YES, ^(id storage) {
        @try {
            [storage setValue:name forKey:@"name"];

            [storage performSelector:NSSelectorFromString(@"setDeserializedActions:")
                          withObject:actionDicts];

            [storage setValue:@(actionCount) forKey:@"actionCount"];

            if (inputTypes) {
                [storage performSelector:NSSelectorFromString(@"setDeserializedInputClasses:")
                              withObject:inputTypes];
            }

            if (workflowTypes || showInShareSheet) {
                NSMutableArray *types = [NSMutableArray array];
                if (workflowTypes) [types addObjectsFromArray:workflowTypes];
                if (showInShareSheet && ![types containsObject:@"ActionExtension"]) {
                    [types addObject:@"ActionExtension"];
                }
                if (![types containsObject:@"NCWidget"]) {
                    [types addObject:@"NCWidget"];
                }
                [storage performSelector:NSSelectorFromString(@"setWorkflowTypes:")
                              withObject:types];
            }

            @try { [storage setValue:@YES forKey:@"showInSearch"]; }
            @catch (NSException *e) { /* optional */ }

            ok = YES;
        } @catch (NSException *e) {
            errMsg = [NSString stringWithFormat:@"%@: %@", e.name, e.reason];
        }
    });

    if (!ok) {
        fprintf(stderr, "error: failed to configure shortcut: %s\n",
                errMsg ? [errMsg UTF8String] : "unknown");
        return 1;
    }

    id identifier = [ref performSelector:NSSelectorFromString(@"identifier")];
    printf("Created shortcut: %s (ID: %s)\n",
           [name UTF8String], [[identifier description] UTF8String]);
    return 0;
}

// ── Delete Command ───────────────────────────────────────────────────────────

static int cmdDelete(NSString *shortcutName) {
    id db = openDatabase();
    if (!db) return 1;

    id ref = findWorkflow(db, shortcutName);
    if (!ref) {
        fprintf(stderr, "error: shortcut '%s' not found\n", [shortcutName UTF8String]);
        return 1;
    }

    id identifier = [ref performSelector:NSSelectorFromString(@"identifier")];

    NSError *error = nil;
    SEL sel = NSSelectorFromString(@"deleteWorkflowRecordWithIdentifier:error:");
    NSMethodSignature *sig = [db methodSignatureForSelector:sel];
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    [inv setSelector:sel];
    [inv setTarget:db];
    [inv retainArguments];
    [inv setArgument:&identifier atIndex:2];
    [inv setArgument:&error atIndex:3];
    [inv invoke];

    printf("Deleted shortcut: %s\n", [shortcutName UTF8String]);
    return 0;
}

// ── Export Command ───────────────────────────────────────────────────────────

static int cmdExport(NSString *shortcutName) {
    id db = openDatabase();
    if (!db) return 1;

    id ref = findWorkflow(db, shortcutName);
    if (!ref) {
        fprintf(stderr, "error: shortcut '%s' not found\n", [shortcutName UTF8String]);
        return 1;
    }

    __block NSArray *exportedActions = nil;
    __block NSString *exportedName = nil;

    accessStorage(db, ref, NO, ^(id storage) {
        @try {
            exportedName = [[storage valueForKey:@"name"] copy];
            exportedActions = [[storage performSelector:NSSelectorFromString(@"deserializedActions")] copy];
        } @catch (NSException *e) {
            fprintf(stderr, "warning: read error: %s\n", [[e reason] UTF8String]);
        }
    });

    if (!exportedActions) {
        fprintf(stderr, "error: could not read actions for '%s'\n", [shortcutName UTF8String]);
        return 1;
    }

    NSDictionary *output = @{
        @"name": exportedName ?: shortcutName,
        @"actions": exportedActions
    };

    NSError *error = nil;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:output
                                                      options:NSJSONWritingPrettyPrinted
                                                        error:&error];
    if (!jsonData) {
        fprintf(stderr, "error: JSON serialization failed: %s\n",
                [[error localizedDescription] UTF8String]);
        return 1;
    }

    printf("%s\n", [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding].UTF8String);
    return 0;
}

// ── List Command ─────────────────────────────────────────────────────────────

static int cmdList(void) {
    int status = system("shortcuts list");
    return WEXITSTATUS(status);
}

// ── Main ─────────────────────────────────────────────────────────────────────

static void printUsage(void) {
    fprintf(stderr,
        "shortcut-maker: Create Apple Shortcuts from the terminal\n\n"
        "Usage:\n"
        "  shortcut-maker create <spec.json>    Create a shortcut from JSON spec\n"
        "  shortcut-maker delete <name>         Delete a shortcut by name\n"
        "  shortcut-maker export <name>         Export shortcut actions as JSON\n"
        "  shortcut-maker list                  List all shortcuts\n\n"
        "JSON spec format:\n"
        "  {\n"
        "    \"name\": \"My Shortcut\",\n"
        "    \"actions\": [\n"
        "      {\n"
        "        \"WFWorkflowActionIdentifier\": \"is.workflow.actions.showresult\",\n"
        "        \"WFWorkflowActionParameters\": { ... }\n"
        "      }\n"
        "    ],\n"
        "    \"showInShareSheet\": true,\n"
        "    \"inputTypes\": [\"WFStringContentItem\", \"WFRichTextContentItem\"],\n"
        "    \"workflowTypes\": [\"NCWidget\", \"ActionExtension\"]\n"
        "  }\n");
}

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        void *handle = dlopen("/System/Library/PrivateFrameworks/WorkflowKit.framework/WorkflowKit", RTLD_LAZY);
        if (!handle) {
            fprintf(stderr, "error: failed to load WorkflowKit framework\n");
            return 1;
        }

        if (argc < 2) { printUsage(); return 1; }

        NSString *cmd = [NSString stringWithUTF8String:argv[1]];

        if ([cmd isEqualToString:@"create"]) {
            if (argc < 3) { fprintf(stderr, "error: create requires a spec file path\n"); return 1; }
            NSString *path = [NSString stringWithUTF8String:argv[2]];
            if (![path hasPrefix:@"/"]) {
                path = [[[NSFileManager defaultManager] currentDirectoryPath] stringByAppendingPathComponent:path];
            }
            return cmdCreate(path);
        }
        else if ([cmd isEqualToString:@"delete"]) {
            if (argc < 3) { fprintf(stderr, "error: delete requires a shortcut name\n"); return 1; }
            NSMutableArray *parts = [NSMutableArray array];
            for (int i = 2; i < argc; i++) [parts addObject:[NSString stringWithUTF8String:argv[i]]];
            return cmdDelete([parts componentsJoinedByString:@" "]);
        }
        else if ([cmd isEqualToString:@"export"]) {
            if (argc < 3) { fprintf(stderr, "error: export requires a shortcut name\n"); return 1; }
            NSMutableArray *parts = [NSMutableArray array];
            for (int i = 2; i < argc; i++) [parts addObject:[NSString stringWithUTF8String:argv[i]]];
            return cmdExport([parts componentsJoinedByString:@" "]);
        }
        else if ([cmd isEqualToString:@"list"]) {
            return cmdList();
        }
        else {
            fprintf(stderr, "error: unknown command '%s'\n", [cmd UTF8String]);
            printUsage();
            return 1;
        }
    }
    return 0;
}

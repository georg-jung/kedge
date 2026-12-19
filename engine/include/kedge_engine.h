/*
 * kedge_engine.h: C ABI of the Kedge engine (KeePassLib + facade, .NET Native AOT).
 *
 * This header is the contract between the engine (engine/src/Kedge.Engine)
 * and the Swift app (apple/KedgeKit). Keep it coarse and small; see
 * docs/architecture.md section 3.1.
 *
 * Conventions
 * - Every fallible function returns a kedge_status. On failure, *out_error
 *   (if non-NULL) receives UTF-8 JSON {"code": <int>, "message": "..."}.
 * - Every kedge_buffer that the engine returns is allocated by the engine and
 *   must be released with kedge_buffer_free(), which zeroes it first. That
 *   makes it safe for secrets.
 * - Input buffers are borrowed only for the duration of the call. The engine
 *   copies what it keeps and does not modify them.
 * - Strings are UTF-8. Entry and group UUIDs are 32-character hex strings,
 *   KeePass's own textual form.
 * - A kedge_db handle may be used from any thread, but calls on the same
 *   handle are serialized inside the engine. kedge_db_open, kedge_db_save,
 *   kedge_db_merge and kedge_db_reload run the KDF and may take seconds, so
 *   never call them on the main thread.
 * - The engine never touches the file system or the network. All I/O is
 *   done by the host.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef KEDGE_ENGINE_H
#define KEDGE_ENGINE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Bumped on any incompatible change to this header or to the JSON schemas. */
#define KEDGE_ABI_VERSION 7

typedef enum kedge_status {
    KEDGE_OK            = 0,
    KEDGE_E_ARGUMENT    = 1,  /* invalid argument (NULL, bad UUID, bad JSON, ...) */
    KEDGE_E_KEY         = 2,  /* composite key does not match the database */
    KEDGE_E_FORMAT      = 3,  /* not a KDBX file, corrupted, or unsupported */
    KEDGE_E_NOT_FOUND   = 4,  /* entry/group/field does not exist */
    KEDGE_E_COMMAND     = 5,  /* the command in kedge_db_apply could not be executed */
    KEDGE_E_DIFFERENT_DATABASE = 6, /* kedge_db_merge: the other file is another database */
    KEDGE_E_READ_ONLY   = 7,  /* the session was opened with a transformed key (see below) */
    KEDGE_E_INTERNAL    = 99
} kedge_status;

/* Engine-owned buffer. Release with kedge_buffer_free(). */
typedef struct kedge_buffer {
    uint8_t *data;
    int64_t  length;
} kedge_buffer;

/*
 * Composite key components as raw bytes. A component is used when its
 * flag/pointer is set:
 * - password: UTF-8 bytes of the master password. has_password distinguishes
 *   "empty password" (has_password=1, length 0) from "no password".
 * - key_file: the key file's full contents, in any format KeePass supports
 *   (XML v1/v2, 32-byte binary, 64 hex chars, or any file, hashed). NULL if none.
 */
typedef struct kedge_key {
    const uint8_t *password;
    int64_t        password_length;
    int32_t        has_password;
    const uint8_t *key_file;
    int64_t        key_file_length;
} kedge_key;

/* Opaque database session. NULL is never a valid handle. */
typedef struct kedge_db_s *kedge_db;

/* Returns KEDGE_ABI_VERSION of the loaded engine. */
int32_t kedge_abi_version(void);

/* Decrypts and parses a KDBX (3.1 or 4.x) file. */
int32_t kedge_db_open(const uint8_t *data, int64_t length, const kedge_key *key,
                      kedge_db *out_db, kedge_buffer *out_error);

/*
 * Quick unlock (docs/architecture.md §4.2). The KDF turns the composite key
 * into a 32-byte transformed key, which with the file's master seed gives
 * its encryption keys. The host may cache it (Kedge: in the keychain,
 * behind Touch ID) to open the same file again without running the KDF.
 * It belongs to the KDF parameters, salt included, and every save
 * randomizes the salt, so a cached key opens only the version it was made
 * for.
 */

/* Identifies the KDF parameters of a database file, salt included: the id
 * its transformed key is cached under (32 bytes, SHA-256). Reads only the
 * outer header and needs no key. */
int32_t kedge_db_kdf_id(const uint8_t *data, int64_t length, kedge_buffer *out_id,
                        kedge_buffer *out_error);

/*
 * Opens a database with a transformed key (32 bytes), without running the
 * KDF. KEDGE_E_KEY if it doesn't open this file (a wrong key, or a key for
 * other KDF parameters). The session is read-only: kedge_db_apply,
 * kedge_db_save and kedge_db_merge fail with KEDGE_E_READ_ONLY. To edit,
 * open the file with its composite key instead. kedge_db_reload fails with
 * KEDGE_E_READ_ONLY too: a version saved since has a new salt, which the
 * key doesn't open. Duplicate UUIDs are repaired in memory only: the
 * snapshot doesn't say modified.
 */
int32_t kedge_db_open_transformed(const uint8_t *data, int64_t length,
                                  const uint8_t *transformed_key, int64_t key_length,
                                  kedge_db *out_db, kedge_buffer *out_error);

/*
 * The transformed key for the database's current KDF parameters, and their
 * id (as kedge_db_kdf_id gives it for the saved file): to refresh the
 * cache. Known after kedge_db_open, after each kedge_db_save and after
 * kedge_db_reload; KEDGE_E_NOT_FOUND after kedge_db_create until the next
 * save, and possibly after kedge_db_merge (of a version with other KDF
 * parameters) or a failed kedge_db_reload. Free out_key with
 * kedge_buffer_free, which zeroes it.
 */
int32_t kedge_db_transformed_key(kedge_db db, kedge_buffer *out_kdf_id,
                                 kedge_buffer *out_key, kedge_buffer *out_error);

/*
 * Creates a new, empty database. options_json may be NULL or
 * {"name": "...", "kdf": "argon2d" | "argon2id" | "aes",
 *  "argon2Memory": bytes, "argon2Iterations": n, "argon2Parallelism": n,
 *  "aesRounds": n}
 */
int32_t kedge_db_create(const kedge_key *key, const uint8_t *options_json,
                        int64_t options_length, kedge_db *out_db,
                        kedge_buffer *out_error);

/* Full non-secret view of the database as JSON (schema: KedgeCore Snapshot). */
int32_t kedge_db_snapshot(kedge_db db, kedge_buffer *out_json, kedge_buffer *out_error);

/* Value of one string field of an entry (UTF-8), e.g. "Password". Works for
 * protected and unprotected fields. version is -1 for the entry itself, or an
 * index into its history as kedge_db_history lists it. */
int32_t kedge_db_get_field(kedge_db db, const char *entry_uuid, int32_t version,
                           const char *field, kedge_buffer *out_value,
                           kedge_buffer *out_error);

/* Contents of an attachment of an entry or of a history version (version as
 * for kedge_db_get_field). The buffer is zeroed on free, like a field's. */
int32_t kedge_db_get_attachment(kedge_db db, const char *entry_uuid, int32_t version,
                                const char *name, kedge_buffer *out_data,
                                kedge_buffer *out_error);

/* An entry's history versions, oldest first, as a JSON array of entries in
 * the snapshot's schema (protected values left out, like in the snapshot). */
int32_t kedge_db_history(kedge_db db, const char *entry_uuid,
                         kedge_buffer *out_json, kedge_buffer *out_error);

/*
 * Applies ONE mutation. Request: a single command object with an "op"
 * discriminator: {"op":"addEntry","group":uuid,"changes":{...}},
 * {"op":"updateEntry","uuid":...,"changes":{...}}, {"op":"deleteEntry","uuid":...,"permanently":bool?},
 * {"op":"moveEntry","uuid":...,"group":...}, {"op":"addGroup","parent":...,"name":...},
 * {"op":"renameGroup","uuid":...,"name":...}, {"op":"moveGroup","uuid":...,"parent":...},
 * {"op":"deleteGroup","uuid":...,"permanently":bool?} or {"op":"restoreEntry","uuid":...,"version":n}
 * (n indexes the history as kedge_db_history lists it; the current state
 * goes into the history first, as KeePass's Restore does). Response: {"created":"<uuid>" (addEntry and
 * addGroup only), "changed":bool}; changed is false for a no-op (an edit that
 * changes nothing, a move to where the item is, an unconfirmed delete that
 * can't go to the recycle bin), which then also doesn't mark
 * the database modified. A failed
 * command changes nothing: the engine
 * validates everything before its first mutation. A delete moves the item to
 * the recycle bin, as KeePass does; with "permanently":true (the user
 * confirmed it) it deletes for good, wherever the item is. Without it, a
 * delete where the item is in the bin or the bin is off changes nothing.
 * Field values in "changes" are plain strings:
 * {"fields":{"Password":{"value":"...","protected":bool?}}}. Attachments are
 * base64: {"attachments":{"name":"<base64>"},"removeAttachments":["name"]};
 * one with an existing name replaces it. Tags are normalized like KeePass
 * (trimmed, de-duplicated, sorted). Expiry: {"expires":bool,"expiry":"<ISO 8601 UTC, whole seconds>"};
 * the time is kept while "expires" is false, as in KeePass. Custom icon:
 * {"customIcon":"<uuid of one in the database>"}, or "" for none (the
 * standard icon shows again); or {"customIconPng":"<base64 PNG>"} for a new
 * one, which reuses an icon in the database with the same bytes. A new icon
 * is added to the database only if the command changes something. Standard
 * icon: {"icon":<0 to 68, KeePass's PwIcon>}; it shows while there's no
 * custom icon.
 * Schemas: KedgeCore DatabaseCommand/CommandResult.
 */
int32_t kedge_db_apply(kedge_db db, const uint8_t *command_json, int64_t length,
                       kedge_buffer *out_result_json, kedge_buffer *out_error);

/* Serializes the database to KDBX bytes and clears the modified flag. */
int32_t kedge_db_save(kedge_db db, kedge_buffer *out_data, kedge_buffer *out_error);

/*
 * Merges another version of the same database into this one using
 * KeePassLib's Synchronize (identical to KeePass's File > Synchronize). The
 * other version must open with THIS database's key: KEDGE_E_KEY if it does
 * not (e.g. the master key was changed elsewhere; Kedge doesn't merge across
 * a key change, see docs/architecture.md §5.2).
 * KEDGE_E_DIFFERENT_DATABASE if the other file is another database (different
 * root group). On error nothing changes.
 */
int32_t kedge_db_merge(kedge_db db, const uint8_t *data, int64_t length,
                       kedge_buffer *out_error);

/*
 * Replaces the database with another version of it, opened with THIS
 * database's key: a version saved elsewhere, while this one has no unsaved
 * changes. Repairs duplicate UUIDs as kedge_db_open does (the snapshot then
 * says modified). KEDGE_E_KEY and KEDGE_E_DIFFERENT_DATABASE as for
 * kedge_db_merge. On error nothing changes.
 */
int32_t kedge_db_reload(kedge_db db, const uint8_t *data, int64_t length,
                        kedge_buffer *out_error);

/* Releases the session and its key material. NULL is a no-op. */
void kedge_db_close(kedge_db db);

/* Zeroes and frees an engine-owned buffer, then sets it to {NULL, 0}.
 * NULL or an empty buffer is a no-op. */
void kedge_buffer_free(kedge_buffer *buffer);

#ifdef __cplusplus
}
#endif

#endif /* KEDGE_ENGINE_H */

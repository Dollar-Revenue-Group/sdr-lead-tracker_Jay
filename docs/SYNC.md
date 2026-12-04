# Connecting the sequence enrollment platform

The tracker doesn't depend on any particular platform. A connector (an n8n workflow or a Supabase
scheduled function) pulls enrollments from the platform's API and hands them to the database. It
runs with the `service_role` key, which is never shipped to the browser.

## Run order

```
run_id = rpc('start_sync', { p_platform: 'hubspot', p_source: 'api' })
for each page of enrollments changed since the last successful sync:
    rpc('ingest_enrollments', { p_rows: page, p_platform: 'hubspot', p_run_id: run_id })
if the platform reports deletions as a list of ids:
    rpc('mark_enrollments_deleted', { p_platform: 'hubspot', p_enrollment_ids: [...], p_run_id: run_id })
rpc('finish_sync', { p_run_id: run_id })                    // success
on any error: rpc('finish_sync', { p_run_id: run_id, p_error: '<message>' })   // shows a banner
```

- **Start point for each run:** the `started_at` of the last successful run in `v_sync_status`, minus an overlap (for example 1 hour). Re-reading rows is safe, because ingest is idempotent.
- **Schedule:** suggested every hour from 7am to 8pm US Eastern on weekdays, plus a nightly full re-read of the last 15 working days to catch late edits and deletions.

## Row format for `p_rows`

A JSON array of objects. Field names are matched loosely, so case, spaces and underscores don't matter.

| Field | Accepted names | Required |
|---|---|---|
| Enrollment ID | `id`, `enrollmentId`, `sequenceEnrollmentId`, `recordId` | Recommended. Without it, a hash of user + contact + sequence + time is used. |
| SDR / user | `userId`, `ownerId`, `enrolledById`, `senderId`, else `userEmail`/`ownerEmail`, else `userName`/`enrolledBy`/`sdr` | Yes, to credit an SDR |
| Contact | `email`/`contactEmail`, `phone`/`mobilePhone`/…, `linkedin`/`linkedinUrl` | At least one |
| Contact name | `contactName`, `name`, or `firstName` + `lastName` | No |
| Sequence | `sequenceId`/`campaignId`, `sequenceName`/`sequence`/`campaign` | No |
| Enrolled at | `enrolledAt`, `enrollmentDate`, `enrolledOn`, `createdAt`, `addedAt`, `date` | Yes. ISO with an offset, an epoch in seconds or ms, or a local date/time (read as US Eastern). |
| Status | `status`, `enrollmentStatus`, `state` | No (stored as-is) |
| Deleted | `deleted`, `isDeleted`, `archived` (`true`/`false`) | No |

Example:

```json
[{ "id": "987654", "userId": "u-123", "userEmail": "regina@…", "contactEmail": "jane@acme.com",
   "sequenceName": "Cold call A", "enrolledAt": "2026-12-04T15:02:11Z", "status": "ACTIVE" }]
```

## Before the first sync

1. Run the sync once. Each platform user appears in `v_platform_users`, unmapped.
2. Map each user to an SDR with `map_platform_user` (the Settings screen). Earlier enrollments are re-attributed automatically.
3. Upload the lead lists. Enrollments that arrived before their list are matched automatically.

## No API yet?

Export the enrollments as a CSV from the platform and send the rows to `ingest_enrollments` with `p_source = 'csv'`. The same rules apply.

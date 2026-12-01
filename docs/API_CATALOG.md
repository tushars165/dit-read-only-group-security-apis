# API catalogue

Generated from the OpenAPI document by `scripts/api-catalog.mjs`. All paths are relative to `/api/v1`.
Interactive docs with request/response schemas: `/docs` on a running server.

**1106 endpoints.**

- [auth](#auth) — 14 endpoints
- [admin](#admin) — 3 endpoints
- [schema](#schema) — 4 endpoints
- [storage](#storage) — 9 endpoints
- [realtime](#realtime) — 1 endpoints
- [jobs](#jobs) — 2 endpoints
- [health](#health) — 1 endpoints
- [core](#core) — 55 endpoints
- [core · actions](#core-actions) — 13 endpoints
- [settings](#settings) — 15 endpoints
- [settings · actions](#settings-actions) — 8 endpoints
- [notifications](#notifications) — 5 endpoints
- [notifications · actions](#notifications-actions) — 1 endpoints
- [workforce](#workforce) — 196 endpoints
- [workforce · actions](#workforce-actions) — 16 endpoints
- [operations](#operations) — 474 endpoints
- [operations · actions](#operations-actions) — 84 endpoints
- [invoicing](#invoicing) — 44 endpoints
- [invoicing · actions](#invoicing-actions) — 20 endpoints
- [recruitment](#recruitment) — 45 endpoints
- [recruitment · actions](#recruitment-actions) — 31 endpoints
- [learning](#learning) — 29 endpoints
- [learning · actions](#learning-actions) — 7 endpoints
- [assessments](#assessments) — 17 endpoints
- [assessments · actions](#assessments-actions) — 12 endpoints

## auth


| Method | Path | Summary |
| --- | --- | --- |
| POST | `/auth/change-password` | Change password |
| POST | `/auth/forgot-password` | Email a password reset link (always succeeds) |
| POST | `/auth/login` | Sign in with email and password |
| POST | `/auth/logout` | Sign out this session, or every session with scope=global |
| GET | `/auth/me` | Current user, profile, effective permissions and companies |
| PATCH | `/auth/me` | Update user metadata (merged) |
| POST | `/auth/refresh` | Exchange a refresh token for a new session (the refresh token rotates) |
| POST | `/auth/resend-confirmation` | Send the confirmation email again (always succeeds) |
| POST | `/auth/reset-password` | Set a new password with the token from the reset email |
| GET | `/auth/sessions` | Active sessions of the current user |
| DELETE | `/auth/sessions/{id}` | Sign out one session |
| POST | `/auth/signup` | Create an account |
| GET | `/auth/signup-mode` | Whether new sign-ups join an existing company instead of creating a workspace |
| POST | `/auth/verify-email` | Confirm an email address with the token from the confirmation email |

## admin


| Method | Path | Summary |
| --- | --- | --- |
| POST | `/admin/employee-logins` | Create a login for an employee |
| POST | `/admin/users/{id}/reactivate` | Re-enable a suspended login |
| POST | `/admin/users/{id}/suspend` | Suspend a login of your company (signs it out everywhere) |

## schema


| Method | Path | Summary |
| --- | --- | --- |
| GET | `/schema` | API modules with their resources and functions |
| GET | `/schema/functions/{name}` | Signature(s) of one function |
| POST | `/schema/reload` | Re-read the database catalogue (service key only), e.g. after running migrations |
| GET | `/schema/resources/{name}` | Columns, keys, relationships and allowed operations of one resource |

## storage


| Method | Path | Summary |
| --- | --- | --- |
| DELETE | `/storage/{bucket}` | Delete files |
| GET | `/storage/{bucket}/list` | List files under a prefix (only files you can read) |
| POST | `/storage/{bucket}/move` | Rename / move a file |
| GET | `/storage/{bucket}/object/{path}` | Download a file you can read |
| GET | `/storage/{bucket}/public/{path}` | Download from a public bucket |
| POST | `/storage/{bucket}/sign` | Create a time-limited download URL |
| GET | `/storage/{bucket}/signed/{path}` | Download through a signed URL (no sign-in needed) |
| POST | `/storage/{bucket}/upload` | Upload a file |
| GET | `/storage/buckets` | List buckets with their size and type limits |

## realtime


| Method | Path | Summary |
| --- | --- | --- |
| GET | `/realtime/stream` | Server-Sent Events stream of row changes |

## jobs


| Method | Path | Summary |
| --- | --- | --- |
| GET | `/jobs` | Background jobs with their last run (service key only) |
| POST | `/jobs/{name}/run` | Run a background job now (service key only) |

## health


| Method | Path | Summary |
| --- | --- | --- |
| GET | `/health` | Liveness + database readiness |

## core


| Method | Path | Summary |
| --- | --- | --- |
| DELETE | `/core/app_feedback` | Delete every app feedback row matching the filters |
| GET | `/core/app_feedback` | List app feedback |
| PATCH | `/core/app_feedback` | Update every app feedback row matching the filters |
| POST | `/core/app_feedback` | Create app feedback |
| DELETE | `/core/app_feedback/{id}` | Delete app feedback |
| GET | `/core/app_feedback/{id}` | Get one app feedback |
| PATCH | `/core/app_feedback/{id}` | Update app feedback |
| GET | `/core/operations_audit_log` | List operations audit log |
| GET | `/core/operations_audit_log/{id}` | Get one operations audit log |
| DELETE | `/core/organizations` | Delete every organizations row matching the filters |
| GET | `/core/organizations` | List organizations |
| PATCH | `/core/organizations` | Update every organizations row matching the filters |
| POST | `/core/organizations` | Create organizations |
| DELETE | `/core/organizations/{id}` | Delete organizations |
| GET | `/core/organizations/{id}` | Get one organizations |
| PATCH | `/core/organizations/{id}` | Update organizations |
| DELETE | `/core/permissions` | Delete every permissions row matching the filters |
| GET | `/core/permissions` | List permissions |
| PATCH | `/core/permissions` | Update every permissions row matching the filters |
| POST | `/core/permissions` | Create permissions |
| DELETE | `/core/permissions/{id}` | Delete permissions |
| GET | `/core/permissions/{id}` | Get one permissions |
| PATCH | `/core/permissions/{id}` | Update permissions |
| DELETE | `/core/profiles` | Delete every profiles row matching the filters |
| GET | `/core/profiles` | List profiles |
| PATCH | `/core/profiles` | Update every profiles row matching the filters |
| POST | `/core/profiles` | Create profiles |
| DELETE | `/core/profiles/{id}` | Delete profiles |
| GET | `/core/profiles/{id}` | Get one profiles |
| PATCH | `/core/profiles/{id}` | Update profiles |
| DELETE | `/core/role_permissions` | Delete every role permissions row matching the filters |
| GET | `/core/role_permissions` | List role permissions |
| PATCH | `/core/role_permissions` | Update every role permissions row matching the filters |
| POST | `/core/role_permissions` | Create role permissions |
| DELETE | `/core/roles` | Delete every roles row matching the filters |
| GET | `/core/roles` | List roles |
| PATCH | `/core/roles` | Update every roles row matching the filters |
| POST | `/core/roles` | Create roles |
| DELETE | `/core/roles/{id}` | Delete roles |
| GET | `/core/roles/{id}` | Get one roles |
| PATCH | `/core/roles/{id}` | Update roles |
| DELETE | `/core/tenants` | Delete every tenants row matching the filters |
| GET | `/core/tenants` | List tenants |
| PATCH | `/core/tenants` | Update every tenants row matching the filters |
| POST | `/core/tenants` | Create tenants |
| DELETE | `/core/tenants/{id}` | Delete tenants |
| GET | `/core/tenants/{id}` | Get one tenants |
| PATCH | `/core/tenants/{id}` | Update tenants |
| DELETE | `/core/user_roles` | Delete every user roles row matching the filters |
| GET | `/core/user_roles` | List user roles |
| PATCH | `/core/user_roles` | Update every user roles row matching the filters |
| POST | `/core/user_roles` | Create user roles |
| DELETE | `/core/user_roles/{id}` | Delete user roles |
| GET | `/core/user_roles/{id}` | Get one user roles |
| PATCH | `/core/user_roles/{id}` | Update user roles |

## core · actions

Business operations — Tenants, profiles, roles, permissions, user roles, audit log, feedback

| Method | Path | Summary |
| --- | --- | --- |
| GET | `/core/rpc/can_grant_role` | can grant role (read-only) |
| POST | `/core/rpc/can_grant_role` | can grant role |
| GET | `/core/rpc/current_tenant_id` | current tenant id (read-only) |
| POST | `/core/rpc/current_tenant_id` | current tenant id |
| GET | `/core/rpc/has_internal_access` | has internal access (read-only) |
| POST | `/core/rpc/has_internal_access` | has internal access |
| GET | `/core/rpc/has_permission` | has permission (read-only) |
| POST | `/core/rpc/has_permission` | has permission |
| GET | `/core/rpc/my_permissions` | my permissions (read-only) |
| POST | `/core/rpc/my_permissions` | my permissions |
| POST | `/core/rpc/update_my_profile` | update my profile |
| GET | `/core/rpc/workspace_user_stats` | workspace user stats (read-only) |
| POST | `/core/rpc/workspace_user_stats` | workspace user stats |

## settings


| Method | Path | Summary |
| --- | --- | --- |
| DELETE | `/settings/branches` | Delete every branches row matching the filters |
| GET | `/settings/branches` | List branches |
| PATCH | `/settings/branches` | Update every branches row matching the filters |
| POST | `/settings/branches` | Create branches |
| DELETE | `/settings/branches/{id}` | Delete branches |
| GET | `/settings/branches/{id}` | Get one branches |
| PATCH | `/settings/branches/{id}` | Update branches |
| POST | `/settings/branches/{id}/restore` | Restore archived branches |
| DELETE | `/settings/themes` | Delete every themes row matching the filters |
| GET | `/settings/themes` | List themes |
| PATCH | `/settings/themes` | Update every themes row matching the filters |
| POST | `/settings/themes` | Create themes |
| DELETE | `/settings/themes/{id}` | Delete themes |
| GET | `/settings/themes/{id}` | Get one themes |
| PATCH | `/settings/themes/{id}` | Update themes |

## settings · actions

Business operations — Companies, locations (branches), themes, timezones

| Method | Path | Summary |
| --- | --- | --- |
| POST | `/settings/rpc/create_company` | create company |
| GET | `/settings/rpc/my_companies` | my companies (read-only) |
| POST | `/settings/rpc/my_companies` | my companies |
| GET | `/settings/rpc/signups_join_existing_company` | signups join existing company (read-only) |
| POST | `/settings/rpc/signups_join_existing_company` | signups join existing company |
| GET | `/settings/rpc/site_timezone` | site timezone (read-only) |
| POST | `/settings/rpc/site_timezone` | site timezone |
| POST | `/settings/rpc/switch_company` | switch company |

## notifications


| Method | Path | Summary |
| --- | --- | --- |
| DELETE | `/notifications/notification_preferences` | Delete every notification preferences row matching the filters |
| GET | `/notifications/notification_preferences` | List notification preferences |
| POST | `/notifications/notification_preferences` | Create notification preferences |
| GET | `/notifications/notifications` | List notifications |
| GET | `/notifications/notifications/{id}` | Get one notifications |

## notifications · actions

Business operations — In-app notifications and notification preferences

| Method | Path | Summary |
| --- | --- | --- |
| POST | `/notifications/rpc/set_notification_preference` | set notification preference |

## workforce


| Method | Path | Summary |
| --- | --- | --- |
| DELETE | `/workforce/attendance` | Delete every attendance row matching the filters |
| GET | `/workforce/attendance` | List attendance |
| PATCH | `/workforce/attendance` | Update every attendance row matching the filters |
| POST | `/workforce/attendance` | Create attendance |
| DELETE | `/workforce/attendance_breaks` | Delete every attendance breaks row matching the filters |
| GET | `/workforce/attendance_breaks` | List attendance breaks |
| PATCH | `/workforce/attendance_breaks` | Update every attendance breaks row matching the filters |
| POST | `/workforce/attendance_breaks` | Create attendance breaks |
| DELETE | `/workforce/attendance_breaks/{id}` | Delete attendance breaks |
| GET | `/workforce/attendance_breaks/{id}` | Get one attendance breaks |
| PATCH | `/workforce/attendance_breaks/{id}` | Update attendance breaks |
| DELETE | `/workforce/attendance_corrections` | Delete every attendance corrections row matching the filters |
| GET | `/workforce/attendance_corrections` | List attendance corrections |
| PATCH | `/workforce/attendance_corrections` | Update every attendance corrections row matching the filters |
| POST | `/workforce/attendance_corrections` | Create attendance corrections |
| DELETE | `/workforce/attendance_corrections/{id}` | Delete attendance corrections |
| GET | `/workforce/attendance_corrections/{id}` | Get one attendance corrections |
| PATCH | `/workforce/attendance_corrections/{id}` | Update attendance corrections |
| GET | `/workforce/attendance_register` | List attendance register |
| DELETE | `/workforce/attendance/{id}` | Delete attendance |
| GET | `/workforce/attendance/{id}` | Get one attendance |
| PATCH | `/workforce/attendance/{id}` | Update attendance |
| DELETE | `/workforce/departments` | Delete every departments row matching the filters |
| GET | `/workforce/departments` | List departments |
| PATCH | `/workforce/departments` | Update every departments row matching the filters |
| POST | `/workforce/departments` | Create departments |
| DELETE | `/workforce/departments/{id}` | Delete departments |
| GET | `/workforce/departments/{id}` | Get one departments |
| PATCH | `/workforce/departments/{id}` | Update departments |
| DELETE | `/workforce/designations` | Delete every designations row matching the filters |
| GET | `/workforce/designations` | List designations |
| PATCH | `/workforce/designations` | Update every designations row matching the filters |
| POST | `/workforce/designations` | Create designations |
| DELETE | `/workforce/designations/{id}` | Delete designations |
| GET | `/workforce/designations/{id}` | Get one designations |
| PATCH | `/workforce/designations/{id}` | Update designations |
| DELETE | `/workforce/employee_allowances` | Delete every employee allowances row matching the filters |
| GET | `/workforce/employee_allowances` | List employee allowances |
| PATCH | `/workforce/employee_allowances` | Update every employee allowances row matching the filters |
| POST | `/workforce/employee_allowances` | Create employee allowances |
| DELETE | `/workforce/employee_allowances/{id}` | Delete employee allowances |
| GET | `/workforce/employee_allowances/{id}` | Get one employee allowances |
| PATCH | `/workforce/employee_allowances/{id}` | Update employee allowances |
| DELETE | `/workforce/employee_availability` | Delete every employee availability row matching the filters |
| GET | `/workforce/employee_availability` | List employee availability |
| PATCH | `/workforce/employee_availability` | Update every employee availability row matching the filters |
| POST | `/workforce/employee_availability` | Create employee availability |
| DELETE | `/workforce/employee_availability/{id}` | Delete employee availability |
| GET | `/workforce/employee_availability/{id}` | Get one employee availability |
| PATCH | `/workforce/employee_availability/{id}` | Update employee availability |
| DELETE | `/workforce/employee_certifications` | Delete every employee certifications row matching the filters |
| GET | `/workforce/employee_certifications` | List employee certifications |
| PATCH | `/workforce/employee_certifications` | Update every employee certifications row matching the filters |
| POST | `/workforce/employee_certifications` | Create employee certifications |
| DELETE | `/workforce/employee_certifications/{id}` | Delete employee certifications |
| GET | `/workforce/employee_certifications/{id}` | Get one employee certifications |
| PATCH | `/workforce/employee_certifications/{id}` | Update employee certifications |
| DELETE | `/workforce/employee_compensation` | Delete every employee compensation row matching the filters |
| GET | `/workforce/employee_compensation` | List employee compensation |
| PATCH | `/workforce/employee_compensation` | Update every employee compensation row matching the filters |
| POST | `/workforce/employee_compensation` | Create employee compensation |
| DELETE | `/workforce/employee_compensation/{id}` | Delete employee compensation |
| GET | `/workforce/employee_compensation/{id}` | Get one employee compensation |
| PATCH | `/workforce/employee_compensation/{id}` | Update employee compensation |
| DELETE | `/workforce/employee_documents` | Delete every employee documents row matching the filters |
| GET | `/workforce/employee_documents` | List employee documents |
| PATCH | `/workforce/employee_documents` | Update every employee documents row matching the filters |
| POST | `/workforce/employee_documents` | Create employee documents |
| DELETE | `/workforce/employee_documents/{id}` | Delete employee documents |
| GET | `/workforce/employee_documents/{id}` | Get one employee documents |
| PATCH | `/workforce/employee_documents/{id}` | Update employee documents |
| DELETE | `/workforce/employee_sites` | Delete every employee sites row matching the filters |
| GET | `/workforce/employee_sites` | List employee sites |
| PATCH | `/workforce/employee_sites` | Update every employee sites row matching the filters |
| POST | `/workforce/employee_sites` | Create employee sites |
| DELETE | `/workforce/employee_sites/{id}` | Delete employee sites |
| GET | `/workforce/employee_sites/{id}` | Get one employee sites |
| PATCH | `/workforce/employee_sites/{id}` | Update employee sites |
| DELETE | `/workforce/employees` | Delete every employees row matching the filters |
| GET | `/workforce/employees` | List employees |
| PATCH | `/workforce/employees` | Update every employees row matching the filters |
| POST | `/workforce/employees` | Create employees |
| DELETE | `/workforce/employees/{id}` | Delete employees |
| GET | `/workforce/employees/{id}` | Get one employees |
| PATCH | `/workforce/employees/{id}` | Update employees |
| DELETE | `/workforce/leave_approvals` | Delete every leave approvals row matching the filters |
| GET | `/workforce/leave_approvals` | List leave approvals |
| PATCH | `/workforce/leave_approvals` | Update every leave approvals row matching the filters |
| POST | `/workforce/leave_approvals` | Create leave approvals |
| DELETE | `/workforce/leave_approvals/{id}` | Delete leave approvals |
| GET | `/workforce/leave_approvals/{id}` | Get one leave approvals |
| PATCH | `/workforce/leave_approvals/{id}` | Update leave approvals |
| DELETE | `/workforce/leave_balances` | Delete every leave balances row matching the filters |
| GET | `/workforce/leave_balances` | List leave balances |
| PATCH | `/workforce/leave_balances` | Update every leave balances row matching the filters |
| POST | `/workforce/leave_balances` | Create leave balances |
| DELETE | `/workforce/leave_balances/{id}` | Delete leave balances |
| GET | `/workforce/leave_balances/{id}` | Get one leave balances |
| PATCH | `/workforce/leave_balances/{id}` | Update leave balances |
| DELETE | `/workforce/leave_requests` | Delete every leave requests row matching the filters |
| GET | `/workforce/leave_requests` | List leave requests |
| PATCH | `/workforce/leave_requests` | Update every leave requests row matching the filters |
| POST | `/workforce/leave_requests` | Create leave requests |
| DELETE | `/workforce/leave_requests/{id}` | Delete leave requests |
| GET | `/workforce/leave_requests/{id}` | Get one leave requests |
| PATCH | `/workforce/leave_requests/{id}` | Update leave requests |
| DELETE | `/workforce/leave_types` | Delete every leave types row matching the filters |
| GET | `/workforce/leave_types` | List leave types |
| PATCH | `/workforce/leave_types` | Update every leave types row matching the filters |
| POST | `/workforce/leave_types` | Create leave types |
| DELETE | `/workforce/leave_types/{id}` | Delete leave types |
| GET | `/workforce/leave_types/{id}` | Get one leave types |
| PATCH | `/workforce/leave_types/{id}` | Update leave types |
| DELETE | `/workforce/license_types` | Delete every license types row matching the filters |
| GET | `/workforce/license_types` | List license types |
| PATCH | `/workforce/license_types` | Update every license types row matching the filters |
| POST | `/workforce/license_types` | Create license types |
| DELETE | `/workforce/license_types/{id}` | Delete license types |
| GET | `/workforce/license_types/{id}` | Get one license types |
| PATCH | `/workforce/license_types/{id}` | Update license types |
| GET | `/workforce/payroll_overtime_rules` | List payroll overtime rules |
| PATCH | `/workforce/payroll_overtime_rules` | Update every payroll overtime rules row matching the filters |
| POST | `/workforce/payroll_overtime_rules` | Create payroll overtime rules |
| GET | `/workforce/payroll_overtime_rules/{id}` | Get one payroll overtime rules |
| PATCH | `/workforce/payroll_overtime_rules/{id}` | Update payroll overtime rules |
| DELETE | `/workforce/payroll_records` | Delete every payroll records row matching the filters |
| GET | `/workforce/payroll_records` | List payroll records |
| PATCH | `/workforce/payroll_records` | Update every payroll records row matching the filters |
| POST | `/workforce/payroll_records` | Create payroll records |
| DELETE | `/workforce/payroll_records/{id}` | Delete payroll records |
| GET | `/workforce/payroll_records/{id}` | Get one payroll records |
| PATCH | `/workforce/payroll_records/{id}` | Update payroll records |
| DELETE | `/workforce/payroll_runs` | Delete every payroll runs row matching the filters |
| GET | `/workforce/payroll_runs` | List payroll runs |
| PATCH | `/workforce/payroll_runs` | Update every payroll runs row matching the filters |
| POST | `/workforce/payroll_runs` | Create payroll runs |
| DELETE | `/workforce/payroll_runs/{id}` | Delete payroll runs |
| GET | `/workforce/payroll_runs/{id}` | Get one payroll runs |
| PATCH | `/workforce/payroll_runs/{id}` | Update payroll runs |
| DELETE | `/workforce/roster_bans` | Delete every roster bans row matching the filters |
| GET | `/workforce/roster_bans` | List roster bans |
| PATCH | `/workforce/roster_bans` | Update every roster bans row matching the filters |
| POST | `/workforce/roster_bans` | Create roster bans |
| DELETE | `/workforce/roster_bans/{id}` | Delete roster bans |
| GET | `/workforce/roster_bans/{id}` | Get one roster bans |
| PATCH | `/workforce/roster_bans/{id}` | Update roster bans |
| DELETE | `/workforce/roster_overrides` | Delete every roster overrides row matching the filters |
| GET | `/workforce/roster_overrides` | List roster overrides |
| PATCH | `/workforce/roster_overrides` | Update every roster overrides row matching the filters |
| POST | `/workforce/roster_overrides` | Create roster overrides |
| DELETE | `/workforce/roster_overrides/{id}` | Delete roster overrides |
| GET | `/workforce/roster_overrides/{id}` | Get one roster overrides |
| PATCH | `/workforce/roster_overrides/{id}` | Update roster overrides |
| DELETE | `/workforce/roster_rules` | Delete every roster rules row matching the filters |
| GET | `/workforce/roster_rules` | List roster rules |
| PATCH | `/workforce/roster_rules` | Update every roster rules row matching the filters |
| POST | `/workforce/roster_rules` | Create roster rules |
| DELETE | `/workforce/roster_rules/{id}` | Delete roster rules |
| GET | `/workforce/roster_rules/{id}` | Get one roster rules |
| PATCH | `/workforce/roster_rules/{id}` | Update roster rules |
| DELETE | `/workforce/schedule_change_history` | Delete every schedule change history row matching the filters |
| GET | `/workforce/schedule_change_history` | List schedule change history |
| PATCH | `/workforce/schedule_change_history` | Update every schedule change history row matching the filters |
| POST | `/workforce/schedule_change_history` | Create schedule change history |
| DELETE | `/workforce/schedule_change_history/{id}` | Delete schedule change history |
| GET | `/workforce/schedule_change_history/{id}` | Get one schedule change history |
| PATCH | `/workforce/schedule_change_history/{id}` | Update schedule change history |
| DELETE | `/workforce/schedule_publications` | Delete every schedule publications row matching the filters |
| GET | `/workforce/schedule_publications` | List schedule publications |
| PATCH | `/workforce/schedule_publications` | Update every schedule publications row matching the filters |
| POST | `/workforce/schedule_publications` | Create schedule publications |
| DELETE | `/workforce/schedule_publications/{id}` | Delete schedule publications |
| GET | `/workforce/schedule_publications/{id}` | Get one schedule publications |
| PATCH | `/workforce/schedule_publications/{id}` | Update schedule publications |
| DELETE | `/workforce/shift_assignments` | Delete every shift assignments row matching the filters |
| GET | `/workforce/shift_assignments` | List shift assignments |
| PATCH | `/workforce/shift_assignments` | Update every shift assignments row matching the filters |
| POST | `/workforce/shift_assignments` | Create shift assignments |
| DELETE | `/workforce/shift_assignments/{id}` | Delete shift assignments |
| GET | `/workforce/shift_assignments/{id}` | Get one shift assignments |
| PATCH | `/workforce/shift_assignments/{id}` | Update shift assignments |
| DELETE | `/workforce/shift_templates` | Delete every shift templates row matching the filters |
| GET | `/workforce/shift_templates` | List shift templates |
| PATCH | `/workforce/shift_templates` | Update every shift templates row matching the filters |
| POST | `/workforce/shift_templates` | Create shift templates |
| DELETE | `/workforce/shift_templates/{id}` | Delete shift templates |
| GET | `/workforce/shift_templates/{id}` | Get one shift templates |
| PATCH | `/workforce/shift_templates/{id}` | Update shift templates |
| GET | `/workforce/shift_windows` | List shift windows |
| DELETE | `/workforce/shifts` | Delete every shifts row matching the filters |
| GET | `/workforce/shifts` | List shifts |
| PATCH | `/workforce/shifts` | Update every shifts row matching the filters |
| POST | `/workforce/shifts` | Create shifts |
| DELETE | `/workforce/shifts/{id}` | Delete shifts |
| GET | `/workforce/shifts/{id}` | Get one shifts |
| PATCH | `/workforce/shifts/{id}` | Update shifts |

## workforce · actions

Business operations — Employees, onboarding, documents, attendance, leave, shifts & scheduling, roster rules, payroll

| Method | Path | Summary |
| --- | --- | --- |
| POST | `/workforce/rpc/certify_duty_day` | certify duty day |
| GET | `/workforce/rpc/current_employee_id` | current employee id (read-only) |
| POST | `/workforce/rpc/current_employee_id` | current employee id |
| POST | `/workforce/rpc/fill_shifts_from_defaults` | fill shifts from defaults |
| POST | `/workforce/rpc/generate_payroll_from_attendance` | generate payroll from attendance |
| GET | `/workforce/rpc/my_finalized_payroll_run_ids` | my finalized payroll run ids (read-only) |
| POST | `/workforce/rpc/my_finalized_payroll_run_ids` | my finalized payroll run ids |
| GET | `/workforce/rpc/my_shifts` | my shifts (read-only) |
| POST | `/workforce/rpc/my_shifts` | my shifts |
| POST | `/workforce/rpc/publish_shifts` | publish shifts |
| POST | `/workforce/rpc/roster_check` | roster check |
| GET | `/workforce/rpc/roster_is_night` | roster is night (read-only) |
| POST | `/workforce/rpc/roster_is_night` | roster is night |
| POST | `/workforce/rpc/save_shift` | save shift |
| POST | `/workforce/rpc/shift_check_in` | shift check in |
| POST | `/workforce/rpc/shift_check_out` | shift check out |

## operations


| Method | Path | Summary |
| --- | --- | --- |
| DELETE | `/operations/asset_assignments` | Delete every asset assignments row matching the filters |
| GET | `/operations/asset_assignments` | List asset assignments |
| PATCH | `/operations/asset_assignments` | Update every asset assignments row matching the filters |
| POST | `/operations/asset_assignments` | Create asset assignments |
| DELETE | `/operations/asset_assignments/{id}` | Delete asset assignments |
| GET | `/operations/asset_assignments/{id}` | Get one asset assignments |
| PATCH | `/operations/asset_assignments/{id}` | Update asset assignments |
| DELETE | `/operations/asset_maintenance` | Delete every asset maintenance row matching the filters |
| GET | `/operations/asset_maintenance` | List asset maintenance |
| PATCH | `/operations/asset_maintenance` | Update every asset maintenance row matching the filters |
| POST | `/operations/asset_maintenance` | Create asset maintenance |
| DELETE | `/operations/asset_maintenance/{id}` | Delete asset maintenance |
| GET | `/operations/asset_maintenance/{id}` | Get one asset maintenance |
| PATCH | `/operations/asset_maintenance/{id}` | Update asset maintenance |
| DELETE | `/operations/assets` | Delete every assets row matching the filters |
| GET | `/operations/assets` | List assets |
| PATCH | `/operations/assets` | Update every assets row matching the filters |
| POST | `/operations/assets` | Create assets |
| DELETE | `/operations/assets/{id}` | Delete assets |
| GET | `/operations/assets/{id}` | Get one assets |
| PATCH | `/operations/assets/{id}` | Update assets |
| POST | `/operations/assets/{id}/restore` | Restore archived assets |
| DELETE | `/operations/buildings` | Delete every buildings row matching the filters |
| GET | `/operations/buildings` | List buildings |
| PATCH | `/operations/buildings` | Update every buildings row matching the filters |
| POST | `/operations/buildings` | Create buildings |
| DELETE | `/operations/buildings/{id}` | Delete buildings |
| GET | `/operations/buildings/{id}` | Get one buildings |
| PATCH | `/operations/buildings/{id}` | Update buildings |
| POST | `/operations/buildings/{id}/restore` | Restore archived buildings |
| GET | `/operations/checkpoint_scans` | List checkpoint scans |
| GET | `/operations/checkpoint_scans/{id}` | Get one checkpoint scans |
| DELETE | `/operations/checkpoint_tasks` | Delete every checkpoint tasks row matching the filters |
| GET | `/operations/checkpoint_tasks` | List checkpoint tasks |
| PATCH | `/operations/checkpoint_tasks` | Update every checkpoint tasks row matching the filters |
| POST | `/operations/checkpoint_tasks` | Create checkpoint tasks |
| DELETE | `/operations/checkpoint_tasks/{id}` | Delete checkpoint tasks |
| GET | `/operations/checkpoint_tasks/{id}` | Get one checkpoint tasks |
| PATCH | `/operations/checkpoint_tasks/{id}` | Update checkpoint tasks |
| GET | `/operations/checkpoint_visits` | List checkpoint visits |
| GET | `/operations/checkpoint_visits/{id}` | Get one checkpoint visits |
| DELETE | `/operations/checkpoints` | Delete every checkpoints row matching the filters |
| GET | `/operations/checkpoints` | List checkpoints |
| PATCH | `/operations/checkpoints` | Update every checkpoints row matching the filters |
| POST | `/operations/checkpoints` | Create checkpoints |
| DELETE | `/operations/checkpoints/{id}` | Delete checkpoints |
| GET | `/operations/checkpoints/{id}` | Get one checkpoints |
| PATCH | `/operations/checkpoints/{id}` | Update checkpoints |
| POST | `/operations/checkpoints/{id}/restore` | Restore archived checkpoints |
| DELETE | `/operations/client_contacts` | Delete every client contacts row matching the filters |
| GET | `/operations/client_contacts` | List client contacts |
| PATCH | `/operations/client_contacts` | Update every client contacts row matching the filters |
| POST | `/operations/client_contacts` | Create client contacts |
| DELETE | `/operations/client_contacts/{id}` | Delete client contacts |
| GET | `/operations/client_contacts/{id}` | Get one client contacts |
| PATCH | `/operations/client_contacts/{id}` | Update client contacts |
| POST | `/operations/client_contacts/{id}/restore` | Restore archived client contacts |
| DELETE | `/operations/clients` | Delete every clients row matching the filters |
| GET | `/operations/clients` | List clients |
| PATCH | `/operations/clients` | Update every clients row matching the filters |
| POST | `/operations/clients` | Create clients |
| DELETE | `/operations/clients/{id}` | Delete clients |
| GET | `/operations/clients/{id}` | Get one clients |
| PATCH | `/operations/clients/{id}` | Update clients |
| POST | `/operations/clients/{id}/restore` | Restore archived clients |
| DELETE | `/operations/contracts` | Delete every contracts row matching the filters |
| GET | `/operations/contracts` | List contracts |
| PATCH | `/operations/contracts` | Update every contracts row matching the filters |
| POST | `/operations/contracts` | Create contracts |
| DELETE | `/operations/contracts/{id}` | Delete contracts |
| GET | `/operations/contracts/{id}` | Get one contracts |
| PATCH | `/operations/contracts/{id}` | Update contracts |
| POST | `/operations/contracts/{id}/restore` | Restore archived contracts |
| DELETE | `/operations/driver_coaching` | Delete every driver coaching row matching the filters |
| GET | `/operations/driver_coaching` | List driver coaching |
| PATCH | `/operations/driver_coaching` | Update every driver coaching row matching the filters |
| POST | `/operations/driver_coaching` | Create driver coaching |
| DELETE | `/operations/driver_coaching/{id}` | Delete driver coaching |
| GET | `/operations/driver_coaching/{id}` | Get one driver coaching |
| PATCH | `/operations/driver_coaching/{id}` | Update driver coaching |
| DELETE | `/operations/driver_events` | Delete every driver events row matching the filters |
| GET | `/operations/driver_events` | List driver events |
| PATCH | `/operations/driver_events` | Update every driver events row matching the filters |
| POST | `/operations/driver_events` | Create driver events |
| DELETE | `/operations/driver_events/{id}` | Delete driver events |
| GET | `/operations/driver_events/{id}` | Get one driver events |
| PATCH | `/operations/driver_events/{id}` | Update driver events |
| GET | `/operations/driver_safety_scores` | List driver safety scores |
| DELETE | `/operations/drivers` | Delete every drivers row matching the filters |
| GET | `/operations/drivers` | List drivers |
| PATCH | `/operations/drivers` | Update every drivers row matching the filters |
| POST | `/operations/drivers` | Create drivers |
| DELETE | `/operations/drivers/{id}` | Delete drivers |
| GET | `/operations/drivers/{id}` | Get one drivers |
| PATCH | `/operations/drivers/{id}` | Update drivers |
| POST | `/operations/drivers/{id}/restore` | Restore archived drivers |
| DELETE | `/operations/duty_status_logs` | Delete every duty status logs row matching the filters |
| GET | `/operations/duty_status_logs` | List duty status logs |
| PATCH | `/operations/duty_status_logs` | Update every duty status logs row matching the filters |
| POST | `/operations/duty_status_logs` | Create duty status logs |
| DELETE | `/operations/duty_status_logs/{id}` | Delete duty status logs |
| GET | `/operations/duty_status_logs/{id}` | Get one duty status logs |
| PATCH | `/operations/duty_status_logs/{id}` | Update duty status logs |
| DELETE | `/operations/facility_alerts` | Delete every facility alerts row matching the filters |
| GET | `/operations/facility_alerts` | List facility alerts |
| PATCH | `/operations/facility_alerts` | Update every facility alerts row matching the filters |
| POST | `/operations/facility_alerts` | Create facility alerts |
| DELETE | `/operations/facility_alerts/{id}` | Delete facility alerts |
| GET | `/operations/facility_alerts/{id}` | Get one facility alerts |
| PATCH | `/operations/facility_alerts/{id}` | Update facility alerts |
| DELETE | `/operations/fleet_alerts` | Delete every fleet alerts row matching the filters |
| GET | `/operations/fleet_alerts` | List fleet alerts |
| PATCH | `/operations/fleet_alerts` | Update every fleet alerts row matching the filters |
| POST | `/operations/fleet_alerts` | Create fleet alerts |
| DELETE | `/operations/fleet_alerts/{id}` | Delete fleet alerts |
| GET | `/operations/fleet_alerts/{id}` | Get one fleet alerts |
| PATCH | `/operations/fleet_alerts/{id}` | Update fleet alerts |
| GET | `/operations/fleet_fuel_efficiency` | List fleet fuel efficiency |
| GET | `/operations/fleet_maintenance_forecast` | List fleet maintenance forecast |
| DELETE | `/operations/fleet_routes` | Delete every fleet routes row matching the filters |
| GET | `/operations/fleet_routes` | List fleet routes |
| PATCH | `/operations/fleet_routes` | Update every fleet routes row matching the filters |
| POST | `/operations/fleet_routes` | Create fleet routes |
| DELETE | `/operations/fleet_routes/{id}` | Delete fleet routes |
| GET | `/operations/fleet_routes/{id}` | Get one fleet routes |
| PATCH | `/operations/fleet_routes/{id}` | Update fleet routes |
| POST | `/operations/fleet_routes/{id}/restore` | Restore archived fleet routes |
| DELETE | `/operations/fleet_settings` | Delete every fleet settings row matching the filters |
| GET | `/operations/fleet_settings` | List fleet settings |
| PATCH | `/operations/fleet_settings` | Update every fleet settings row matching the filters |
| POST | `/operations/fleet_settings` | Create fleet settings |
| DELETE | `/operations/fleet_settings/{id}` | Delete fleet settings |
| GET | `/operations/fleet_settings/{id}` | Get one fleet settings |
| PATCH | `/operations/fleet_settings/{id}` | Update fleet settings |
| GET | `/operations/fleet_vehicle_costs` | List fleet vehicle costs |
| DELETE | `/operations/floors` | Delete every floors row matching the filters |
| GET | `/operations/floors` | List floors |
| PATCH | `/operations/floors` | Update every floors row matching the filters |
| POST | `/operations/floors` | Create floors |
| DELETE | `/operations/floors/{id}` | Delete floors |
| GET | `/operations/floors/{id}` | Get one floors |
| PATCH | `/operations/floors/{id}` | Update floors |
| POST | `/operations/floors/{id}/restore` | Restore archived floors |
| DELETE | `/operations/fuel_logs` | Delete every fuel logs row matching the filters |
| GET | `/operations/fuel_logs` | List fuel logs |
| PATCH | `/operations/fuel_logs` | Update every fuel logs row matching the filters |
| POST | `/operations/fuel_logs` | Create fuel logs |
| DELETE | `/operations/fuel_logs/{id}` | Delete fuel logs |
| GET | `/operations/fuel_logs/{id}` | Get one fuel logs |
| PATCH | `/operations/fuel_logs/{id}` | Update fuel logs |
| GET | `/operations/gps_locations` | List gps locations |
| GET | `/operations/gps_locations/{id}` | Get one gps locations |
| DELETE | `/operations/guard_tours` | Delete every guard tours row matching the filters |
| GET | `/operations/guard_tours` | List guard tours |
| PATCH | `/operations/guard_tours` | Update every guard tours row matching the filters |
| POST | `/operations/guard_tours` | Create guard tours |
| DELETE | `/operations/guard_tours/{id}` | Delete guard tours |
| GET | `/operations/guard_tours/{id}` | Get one guard tours |
| PATCH | `/operations/guard_tours/{id}` | Update guard tours |
| DELETE | `/operations/incident_attachments` | Delete every incident attachments row matching the filters |
| GET | `/operations/incident_attachments` | List incident attachments |
| PATCH | `/operations/incident_attachments` | Update every incident attachments row matching the filters |
| POST | `/operations/incident_attachments` | Create incident attachments |
| DELETE | `/operations/incident_attachments/{id}` | Delete incident attachments |
| GET | `/operations/incident_attachments/{id}` | Get one incident attachments |
| PATCH | `/operations/incident_attachments/{id}` | Update incident attachments |
| GET | `/operations/incident_dispatches` | List incident dispatches |
| GET | `/operations/incident_dispatches/{id}` | Get one incident dispatches |
| GET | `/operations/incident_events` | List incident events |
| GET | `/operations/incident_events/{id}` | Get one incident events |
| DELETE | `/operations/incident_reporters` | Delete every incident reporters row matching the filters |
| GET | `/operations/incident_reporters` | List incident reporters |
| PATCH | `/operations/incident_reporters` | Update every incident reporters row matching the filters |
| POST | `/operations/incident_reporters` | Create incident reporters |
| DELETE | `/operations/incident_reporters/{id}` | Delete incident reporters |
| GET | `/operations/incident_reporters/{id}` | Get one incident reporters |
| PATCH | `/operations/incident_reporters/{id}` | Update incident reporters |
| DELETE | `/operations/incidents` | Delete every incidents row matching the filters |
| GET | `/operations/incidents` | List incidents |
| PATCH | `/operations/incidents` | Update every incidents row matching the filters |
| POST | `/operations/incidents` | Create incidents |
| DELETE | `/operations/incidents/{id}` | Delete incidents |
| GET | `/operations/incidents/{id}` | Get one incidents |
| PATCH | `/operations/incidents/{id}` | Update incidents |
| POST | `/operations/incidents/{id}/restore` | Restore archived incidents |
| GET | `/operations/inspection_results` | List inspection results |
| PATCH | `/operations/inspection_results` | Update every inspection results row matching the filters |
| GET | `/operations/inspection_results/{id}` | Get one inspection results |
| PATCH | `/operations/inspection_results/{id}` | Update inspection results |
| DELETE | `/operations/inspection_template_items` | Delete every inspection template items row matching the filters |
| GET | `/operations/inspection_template_items` | List inspection template items |
| PATCH | `/operations/inspection_template_items` | Update every inspection template items row matching the filters |
| POST | `/operations/inspection_template_items` | Create inspection template items |
| DELETE | `/operations/inspection_template_items/{id}` | Delete inspection template items |
| GET | `/operations/inspection_template_items/{id}` | Get one inspection template items |
| PATCH | `/operations/inspection_template_items/{id}` | Update inspection template items |
| DELETE | `/operations/inspection_templates` | Delete every inspection templates row matching the filters |
| GET | `/operations/inspection_templates` | List inspection templates |
| PATCH | `/operations/inspection_templates` | Update every inspection templates row matching the filters |
| POST | `/operations/inspection_templates` | Create inspection templates |
| DELETE | `/operations/inspection_templates/{id}` | Delete inspection templates |
| GET | `/operations/inspection_templates/{id}` | Get one inspection templates |
| PATCH | `/operations/inspection_templates/{id}` | Update inspection templates |
| POST | `/operations/inspection_templates/{id}/restore` | Restore archived inspection templates |
| DELETE | `/operations/inspections` | Delete every inspections row matching the filters |
| GET | `/operations/inspections` | List inspections |
| PATCH | `/operations/inspections` | Update every inspections row matching the filters |
| POST | `/operations/inspections` | Create inspections |
| DELETE | `/operations/inspections/{id}` | Delete inspections |
| GET | `/operations/inspections/{id}` | Get one inspections |
| PATCH | `/operations/inspections/{id}` | Update inspections |
| DELETE | `/operations/inventory_items` | Delete every inventory items row matching the filters |
| GET | `/operations/inventory_items` | List inventory items |
| PATCH | `/operations/inventory_items` | Update every inventory items row matching the filters |
| POST | `/operations/inventory_items` | Create inventory items |
| DELETE | `/operations/inventory_items/{id}` | Delete inventory items |
| GET | `/operations/inventory_items/{id}` | Get one inventory items |
| PATCH | `/operations/inventory_items/{id}` | Update inventory items |
| POST | `/operations/inventory_items/{id}/restore` | Restore archived inventory items |
| DELETE | `/operations/inventory_locations` | Delete every inventory locations row matching the filters |
| GET | `/operations/inventory_locations` | List inventory locations |
| PATCH | `/operations/inventory_locations` | Update every inventory locations row matching the filters |
| POST | `/operations/inventory_locations` | Create inventory locations |
| DELETE | `/operations/inventory_locations/{id}` | Delete inventory locations |
| GET | `/operations/inventory_locations/{id}` | Get one inventory locations |
| PATCH | `/operations/inventory_locations/{id}` | Update inventory locations |
| POST | `/operations/inventory_locations/{id}/restore` | Restore archived inventory locations |
| GET | `/operations/inventory_stock` | List inventory stock |
| GET | `/operations/inventory_stock/{id}` | Get one inventory stock |
| DELETE | `/operations/maintenance_records` | Delete every maintenance records row matching the filters |
| GET | `/operations/maintenance_records` | List maintenance records |
| PATCH | `/operations/maintenance_records` | Update every maintenance records row matching the filters |
| POST | `/operations/maintenance_records` | Create maintenance records |
| DELETE | `/operations/maintenance_records/{id}` | Delete maintenance records |
| GET | `/operations/maintenance_records/{id}` | Get one maintenance records |
| PATCH | `/operations/maintenance_records/{id}` | Update maintenance records |
| DELETE | `/operations/maintenance_schedules` | Delete every maintenance schedules row matching the filters |
| GET | `/operations/maintenance_schedules` | List maintenance schedules |
| PATCH | `/operations/maintenance_schedules` | Update every maintenance schedules row matching the filters |
| POST | `/operations/maintenance_schedules` | Create maintenance schedules |
| DELETE | `/operations/maintenance_schedules/{id}` | Delete maintenance schedules |
| GET | `/operations/maintenance_schedules/{id}` | Get one maintenance schedules |
| PATCH | `/operations/maintenance_schedules/{id}` | Update maintenance schedules |
| DELETE | `/operations/officer_assignments` | Delete every officer assignments row matching the filters |
| GET | `/operations/officer_assignments` | List officer assignments |
| PATCH | `/operations/officer_assignments` | Update every officer assignments row matching the filters |
| POST | `/operations/officer_assignments` | Create officer assignments |
| DELETE | `/operations/officer_assignments/{id}` | Delete officer assignments |
| GET | `/operations/officer_assignments/{id}` | Get one officer assignments |
| PATCH | `/operations/officer_assignments/{id}` | Update officer assignments |
| DELETE | `/operations/operational_areas` | Delete every operational areas row matching the filters |
| GET | `/operations/operational_areas` | List operational areas |
| PATCH | `/operations/operational_areas` | Update every operational areas row matching the filters |
| POST | `/operations/operational_areas` | Create operational areas |
| DELETE | `/operations/operational_areas/{id}` | Delete operational areas |
| GET | `/operations/operational_areas/{id}` | Get one operational areas |
| PATCH | `/operations/operational_areas/{id}` | Update operational areas |
| POST | `/operations/operational_areas/{id}/restore` | Restore archived operational areas |
| DELETE | `/operations/patrol_routes` | Delete every patrol routes row matching the filters |
| GET | `/operations/patrol_routes` | List patrol routes |
| PATCH | `/operations/patrol_routes` | Update every patrol routes row matching the filters |
| POST | `/operations/patrol_routes` | Create patrol routes |
| DELETE | `/operations/patrol_routes/{id}` | Delete patrol routes |
| GET | `/operations/patrol_routes/{id}` | Get one patrol routes |
| PATCH | `/operations/patrol_routes/{id}` | Update patrol routes |
| POST | `/operations/patrol_routes/{id}/restore` | Restore archived patrol routes |
| GET | `/operations/patrol_sessions` | List patrol sessions |
| GET | `/operations/patrol_sessions/{id}` | Get one patrol sessions |
| DELETE | `/operations/qr_codes` | Delete every qr codes row matching the filters |
| GET | `/operations/qr_codes` | List qr codes |
| PATCH | `/operations/qr_codes` | Update every qr codes row matching the filters |
| POST | `/operations/qr_codes` | Create qr codes |
| DELETE | `/operations/qr_codes/{id}` | Delete qr codes |
| GET | `/operations/qr_codes/{id}` | Get one qr codes |
| PATCH | `/operations/qr_codes/{id}` | Update qr codes |
| DELETE | `/operations/route_checkpoints` | Delete every route checkpoints row matching the filters |
| GET | `/operations/route_checkpoints` | List route checkpoints |
| PATCH | `/operations/route_checkpoints` | Update every route checkpoints row matching the filters |
| POST | `/operations/route_checkpoints` | Create route checkpoints |
| DELETE | `/operations/route_checkpoints/{id}` | Delete route checkpoints |
| GET | `/operations/route_checkpoints/{id}` | Get one route checkpoints |
| PATCH | `/operations/route_checkpoints/{id}` | Update route checkpoints |
| DELETE | `/operations/security_alerts` | Delete every security alerts row matching the filters |
| GET | `/operations/security_alerts` | List security alerts |
| PATCH | `/operations/security_alerts` | Update every security alerts row matching the filters |
| POST | `/operations/security_alerts` | Create security alerts |
| DELETE | `/operations/security_alerts/{id}` | Delete security alerts |
| GET | `/operations/security_alerts/{id}` | Get one security alerts |
| PATCH | `/operations/security_alerts/{id}` | Update security alerts |
| DELETE | `/operations/security_officers` | Delete every security officers row matching the filters |
| GET | `/operations/security_officers` | List security officers |
| PATCH | `/operations/security_officers` | Update every security officers row matching the filters |
| POST | `/operations/security_officers` | Create security officers |
| DELETE | `/operations/security_officers/{id}` | Delete security officers |
| GET | `/operations/security_officers/{id}` | Get one security officers |
| PATCH | `/operations/security_officers/{id}` | Update security officers |
| POST | `/operations/security_officers/{id}/restore` | Restore archived security officers |
| GET | `/operations/security_post_coverage` | List security post coverage |
| DELETE | `/operations/security_posts` | Delete every security posts row matching the filters |
| GET | `/operations/security_posts` | List security posts |
| PATCH | `/operations/security_posts` | Update every security posts row matching the filters |
| POST | `/operations/security_posts` | Create security posts |
| DELETE | `/operations/security_posts/{id}` | Delete security posts |
| GET | `/operations/security_posts/{id}` | Get one security posts |
| PATCH | `/operations/security_posts/{id}` | Update security posts |
| POST | `/operations/security_posts/{id}/restore` | Restore archived security posts |
| DELETE | `/operations/site_checkin_codes` | Delete every site checkin codes row matching the filters |
| GET | `/operations/site_checkin_codes` | List site checkin codes |
| PATCH | `/operations/site_checkin_codes` | Update every site checkin codes row matching the filters |
| POST | `/operations/site_checkin_codes` | Create site checkin codes |
| DELETE | `/operations/site_checkin_codes/{id}` | Delete site checkin codes |
| GET | `/operations/site_checkin_codes/{id}` | Get one site checkin codes |
| PATCH | `/operations/site_checkin_codes/{id}` | Update site checkin codes |
| DELETE | `/operations/site_contacts` | Delete every site contacts row matching the filters |
| GET | `/operations/site_contacts` | List site contacts |
| PATCH | `/operations/site_contacts` | Update every site contacts row matching the filters |
| POST | `/operations/site_contacts` | Create site contacts |
| DELETE | `/operations/site_contacts/{id}` | Delete site contacts |
| GET | `/operations/site_contacts/{id}` | Get one site contacts |
| PATCH | `/operations/site_contacts/{id}` | Update site contacts |
| POST | `/operations/site_contacts/{id}/restore` | Restore archived site contacts |
| DELETE | `/operations/site_documents` | Delete every site documents row matching the filters |
| GET | `/operations/site_documents` | List site documents |
| PATCH | `/operations/site_documents` | Update every site documents row matching the filters |
| POST | `/operations/site_documents` | Create site documents |
| DELETE | `/operations/site_documents/{id}` | Delete site documents |
| GET | `/operations/site_documents/{id}` | Get one site documents |
| PATCH | `/operations/site_documents/{id}` | Update site documents |
| POST | `/operations/site_documents/{id}/restore` | Restore archived site documents |
| DELETE | `/operations/site_operating_hours` | Delete every site operating hours row matching the filters |
| GET | `/operations/site_operating_hours` | List site operating hours |
| PATCH | `/operations/site_operating_hours` | Update every site operating hours row matching the filters |
| POST | `/operations/site_operating_hours` | Create site operating hours |
| DELETE | `/operations/site_operating_hours/{id}` | Delete site operating hours |
| GET | `/operations/site_operating_hours/{id}` | Get one site operating hours |
| PATCH | `/operations/site_operating_hours/{id}` | Update site operating hours |
| DELETE | `/operations/site_owners` | Delete every site owners row matching the filters |
| GET | `/operations/site_owners` | List site owners |
| PATCH | `/operations/site_owners` | Update every site owners row matching the filters |
| POST | `/operations/site_owners` | Create site owners |
| DELETE | `/operations/site_owners/{id}` | Delete site owners |
| GET | `/operations/site_owners/{id}` | Get one site owners |
| PATCH | `/operations/site_owners/{id}` | Update site owners |
| DELETE | `/operations/site_security_config` | Delete every site security config row matching the filters |
| GET | `/operations/site_security_config` | List site security config |
| PATCH | `/operations/site_security_config` | Update every site security config row matching the filters |
| POST | `/operations/site_security_config` | Create site security config |
| DELETE | `/operations/site_security_config/{id}` | Delete site security config |
| GET | `/operations/site_security_config/{id}` | Get one site security config |
| PATCH | `/operations/site_security_config/{id}` | Update site security config |
| GET | `/operations/site_visits` | List site visits |
| GET | `/operations/site_visits/{id}` | Get one site visits |
| DELETE | `/operations/sites` | Delete every sites row matching the filters |
| GET | `/operations/sites` | List sites |
| PATCH | `/operations/sites` | Update every sites row matching the filters |
| POST | `/operations/sites` | Create sites |
| DELETE | `/operations/sites/{id}` | Delete sites |
| GET | `/operations/sites/{id}` | Get one sites |
| PATCH | `/operations/sites/{id}` | Update sites |
| POST | `/operations/sites/{id}/restore` | Restore archived sites |
| DELETE | `/operations/sla_policies` | Delete every sla policies row matching the filters |
| GET | `/operations/sla_policies` | List sla policies |
| PATCH | `/operations/sla_policies` | Update every sla policies row matching the filters |
| POST | `/operations/sla_policies` | Create sla policies |
| DELETE | `/operations/sla_policies/{id}` | Delete sla policies |
| GET | `/operations/sla_policies/{id}` | Get one sla policies |
| PATCH | `/operations/sla_policies/{id}` | Update sla policies |
| POST | `/operations/sla_policies/{id}/restore` | Restore archived sla policies |
| GET | `/operations/stock_movements` | List stock movements |
| GET | `/operations/stock_movements/{id}` | Get one stock movements |
| GET | `/operations/task_completions` | List task completions |
| GET | `/operations/task_completions/{id}` | Get one task completions |
| DELETE | `/operations/trips` | Delete every trips row matching the filters |
| GET | `/operations/trips` | List trips |
| PATCH | `/operations/trips` | Update every trips row matching the filters |
| POST | `/operations/trips` | Create trips |
| DELETE | `/operations/trips/{id}` | Delete trips |
| GET | `/operations/trips/{id}` | Get one trips |
| PATCH | `/operations/trips/{id}` | Update trips |
| DELETE | `/operations/vehicle_assignments` | Delete every vehicle assignments row matching the filters |
| GET | `/operations/vehicle_assignments` | List vehicle assignments |
| PATCH | `/operations/vehicle_assignments` | Update every vehicle assignments row matching the filters |
| POST | `/operations/vehicle_assignments` | Create vehicle assignments |
| DELETE | `/operations/vehicle_assignments/{id}` | Delete vehicle assignments |
| GET | `/operations/vehicle_assignments/{id}` | Get one vehicle assignments |
| PATCH | `/operations/vehicle_assignments/{id}` | Update vehicle assignments |
| DELETE | `/operations/vehicle_documents` | Delete every vehicle documents row matching the filters |
| GET | `/operations/vehicle_documents` | List vehicle documents |
| PATCH | `/operations/vehicle_documents` | Update every vehicle documents row matching the filters |
| POST | `/operations/vehicle_documents` | Create vehicle documents |
| DELETE | `/operations/vehicle_documents/{id}` | Delete vehicle documents |
| GET | `/operations/vehicle_documents/{id}` | Get one vehicle documents |
| PATCH | `/operations/vehicle_documents/{id}` | Update vehicle documents |
| GET | `/operations/vehicle_idle_daily` | List vehicle idle daily |
| DELETE | `/operations/vehicle_inspections` | Delete every vehicle inspections row matching the filters |
| GET | `/operations/vehicle_inspections` | List vehicle inspections |
| PATCH | `/operations/vehicle_inspections` | Update every vehicle inspections row matching the filters |
| POST | `/operations/vehicle_inspections` | Create vehicle inspections |
| DELETE | `/operations/vehicle_inspections/{id}` | Delete vehicle inspections |
| GET | `/operations/vehicle_inspections/{id}` | Get one vehicle inspections |
| PATCH | `/operations/vehicle_inspections/{id}` | Update vehicle inspections |
| GET | `/operations/vehicle_latest_location` | List vehicle latest location |
| GET | `/operations/vehicle_latest_telemetry` | List vehicle latest telemetry |
| DELETE | `/operations/vehicle_lifecycle` | Delete every vehicle lifecycle row matching the filters |
| GET | `/operations/vehicle_lifecycle` | List vehicle lifecycle |
| PATCH | `/operations/vehicle_lifecycle` | Update every vehicle lifecycle row matching the filters |
| POST | `/operations/vehicle_lifecycle` | Create vehicle lifecycle |
| DELETE | `/operations/vehicle_lifecycle/{id}` | Delete vehicle lifecycle |
| GET | `/operations/vehicle_lifecycle/{id}` | Get one vehicle lifecycle |
| PATCH | `/operations/vehicle_lifecycle/{id}` | Update vehicle lifecycle |
| GET | `/operations/vehicle_telemetry` | List vehicle telemetry |
| GET | `/operations/vehicle_telemetry/{id}` | Get one vehicle telemetry |
| DELETE | `/operations/vehicles` | Delete every vehicles row matching the filters |
| GET | `/operations/vehicles` | List vehicles |
| PATCH | `/operations/vehicles` | Update every vehicles row matching the filters |
| POST | `/operations/vehicles` | Create vehicles |
| DELETE | `/operations/vehicles/{id}` | Delete vehicles |
| GET | `/operations/vehicles/{id}` | Get one vehicles |
| PATCH | `/operations/vehicles/{id}` | Update vehicles |
| POST | `/operations/vehicles/{id}/restore` | Restore archived vehicles |
| DELETE | `/operations/vendor_documents` | Delete every vendor documents row matching the filters |
| GET | `/operations/vendor_documents` | List vendor documents |
| PATCH | `/operations/vendor_documents` | Update every vendor documents row matching the filters |
| POST | `/operations/vendor_documents` | Create vendor documents |
| DELETE | `/operations/vendor_documents/{id}` | Delete vendor documents |
| GET | `/operations/vendor_documents/{id}` | Get one vendor documents |
| PATCH | `/operations/vendor_documents/{id}` | Update vendor documents |
| DELETE | `/operations/vendors` | Delete every vendors row matching the filters |
| GET | `/operations/vendors` | List vendors |
| PATCH | `/operations/vendors` | Update every vendors row matching the filters |
| POST | `/operations/vendors` | Create vendors |
| DELETE | `/operations/vendors/{id}` | Delete vendors |
| GET | `/operations/vendors/{id}` | Get one vendors |
| PATCH | `/operations/vendors/{id}` | Update vendors |
| POST | `/operations/vendors/{id}/restore` | Restore archived vendors |
| GET | `/operations/work_order_assignments` | List work order assignments |
| GET | `/operations/work_order_assignments/{id}` | Get one work order assignments |
| DELETE | `/operations/work_order_attachments` | Delete every work order attachments row matching the filters |
| GET | `/operations/work_order_attachments` | List work order attachments |
| PATCH | `/operations/work_order_attachments` | Update every work order attachments row matching the filters |
| POST | `/operations/work_order_attachments` | Create work order attachments |
| DELETE | `/operations/work_order_attachments/{id}` | Delete work order attachments |
| GET | `/operations/work_order_attachments/{id}` | Get one work order attachments |
| PATCH | `/operations/work_order_attachments/{id}` | Update work order attachments |
| DELETE | `/operations/work_order_comments` | Delete every work order comments row matching the filters |
| GET | `/operations/work_order_comments` | List work order comments |
| PATCH | `/operations/work_order_comments` | Update every work order comments row matching the filters |
| POST | `/operations/work_order_comments` | Create work order comments |
| DELETE | `/operations/work_order_comments/{id}` | Delete work order comments |
| GET | `/operations/work_order_comments/{id}` | Get one work order comments |
| PATCH | `/operations/work_order_comments/{id}` | Update work order comments |
| DELETE | `/operations/work_order_counters` | Delete every work order counters row matching the filters |
| GET | `/operations/work_order_counters` | List work order counters |
| PATCH | `/operations/work_order_counters` | Update every work order counters row matching the filters |
| POST | `/operations/work_order_counters` | Create work order counters |
| DELETE | `/operations/work_order_counters/{id}` | Delete work order counters |
| GET | `/operations/work_order_counters/{id}` | Get one work order counters |
| PATCH | `/operations/work_order_counters/{id}` | Update work order counters |
| DELETE | `/operations/work_orders` | Delete every work orders row matching the filters |
| GET | `/operations/work_orders` | List work orders |
| PATCH | `/operations/work_orders` | Update every work orders row matching the filters |
| POST | `/operations/work_orders` | Create work orders |
| DELETE | `/operations/work_orders/{id}` | Delete work orders |
| GET | `/operations/work_orders/{id}` | Get one work orders |
| PATCH | `/operations/work_orders/{id}` | Update work orders |
| POST | `/operations/work_orders/{id}/restore` | Restore archived work orders |
| DELETE | `/operations/zones` | Delete every zones row matching the filters |
| GET | `/operations/zones` | List zones |
| PATCH | `/operations/zones` | Update every zones row matching the filters |
| POST | `/operations/zones` | Create zones |
| DELETE | `/operations/zones/{id}` | Delete zones |
| GET | `/operations/zones/{id}` | Get one zones |
| PATCH | `/operations/zones/{id}` | Update zones |
| POST | `/operations/zones/{id}/restore` | Restore archived zones |

## operations · actions

Business operations — Clients, sites, security posts & officers, guard tours, checkpoints & patrols, incidents & dispatch, fleet & GPS, vendors, assets, inventory, work orders, inspections, SLA, facility alerts, analytics

| Method | Path | Summary |
| --- | --- | --- |
| POST | `/operations/rpc/add_incident_note` | add incident note |
| GET | `/operations/rpc/analytics_check_range` | analytics check range (read-only) |
| POST | `/operations/rpc/analytics_check_range` | analytics check range |
| GET | `/operations/rpc/analytics_dispatch` | analytics dispatch (read-only) |
| POST | `/operations/rpc/analytics_dispatch` | analytics dispatch |
| GET | `/operations/rpc/analytics_fleet` | analytics fleet (read-only) |
| POST | `/operations/rpc/analytics_fleet` | analytics fleet |
| GET | `/operations/rpc/analytics_fleet_insights` | analytics fleet insights (read-only) |
| POST | `/operations/rpc/analytics_fleet_insights` | analytics fleet insights |
| GET | `/operations/rpc/analytics_incidents` | analytics incidents (read-only) |
| POST | `/operations/rpc/analytics_incidents` | analytics incidents |
| GET | `/operations/rpc/analytics_maintenance` | analytics maintenance (read-only) |
| POST | `/operations/rpc/analytics_maintenance` | analytics maintenance |
| GET | `/operations/rpc/analytics_patrols` | analytics patrols (read-only) |
| POST | `/operations/rpc/analytics_patrols` | analytics patrols |
| GET | `/operations/rpc/analytics_site_performance` | analytics site performance (read-only) |
| POST | `/operations/rpc/analytics_site_performance` | analytics site performance |
| GET | `/operations/rpc/analytics_site_visits` | analytics site visits (read-only) |
| POST | `/operations/rpc/analytics_site_visits` | analytics site visits |
| GET | `/operations/rpc/analytics_sla` | analytics sla (read-only) |
| POST | `/operations/rpc/analytics_sla` | analytics sla |
| GET | `/operations/rpc/analytics_wo` | analytics wo (read-only) |
| POST | `/operations/rpc/analytics_wo` | analytics wo |
| GET | `/operations/rpc/analytics_work_orders` | analytics work orders (read-only) |
| POST | `/operations/rpc/analytics_work_orders` | analytics work orders |
| GET | `/operations/rpc/can_dispatch` | can dispatch (read-only) |
| POST | `/operations/rpc/can_dispatch` | can dispatch |
| POST | `/operations/rpc/cancel_dispatch` | cancel dispatch |
| GET | `/operations/rpc/checkpoint_by_code` | checkpoint by code (read-only) |
| POST | `/operations/rpc/checkpoint_by_code` | checkpoint by code |
| POST | `/operations/rpc/checkpoint_visit_complete` | checkpoint visit complete |
| POST | `/operations/rpc/checkpoint_visit_start` | checkpoint visit start |
| POST | `/operations/rpc/complete_inspection` | complete inspection |
| POST | `/operations/rpc/complete_patrol_session` | complete patrol session |
| POST | `/operations/rpc/complete_patrol_task` | complete patrol task |
| GET | `/operations/rpc/dispatch_candidates` | dispatch candidates (read-only) |
| POST | `/operations/rpc/dispatch_candidates` | dispatch candidates |
| POST | `/operations/rpc/dispatch_incident` | dispatch incident |
| GET | `/operations/rpc/distance_m` | distance m (read-only) |
| POST | `/operations/rpc/distance_m` | distance m |
| POST | `/operations/rpc/end_trip` | end trip |
| POST | `/operations/rpc/evaluate_my_tenant_facility` | evaluate my tenant facility |
| POST | `/operations/rpc/evaluate_my_tenant_fleet` | evaluate my tenant fleet |
| POST | `/operations/rpc/evaluate_my_tenant_patrols` | evaluate my tenant patrols |
| GET | `/operations/rpc/incident_status_label` | incident status label (read-only) |
| POST | `/operations/rpc/incident_status_label` | incident status label |
| GET | `/operations/rpc/is_my_patrol_session` | is my patrol session (read-only) |
| POST | `/operations/rpc/is_my_patrol_session` | is my patrol session |
| POST | `/operations/rpc/log_incident_report` | log incident report |
| GET | `/operations/rpc/my_officer_setup` | my officer setup (read-only) |
| POST | `/operations/rpc/my_officer_setup` | my officer setup |
| GET | `/operations/rpc/my_sites` | my sites (read-only) |
| POST | `/operations/rpc/my_sites` | my sites |
| POST | `/operations/rpc/my_tenant_hos_status` | my tenant hos status |
| GET | `/operations/rpc/operations_alert_category` | operations alert category (read-only) |
| POST | `/operations/rpc/operations_alert_category` | operations alert category |
| GET | `/operations/rpc/operations_can_manage` | operations can manage (read-only) |
| POST | `/operations/rpc/operations_can_manage` | operations can manage |
| GET | `/operations/rpc/operations_current_driver_id` | operations current driver id (read-only) |
| POST | `/operations/rpc/operations_current_driver_id` | operations current driver id |
| GET | `/operations/rpc/operations_current_officer_id` | operations current officer id (read-only) |
| POST | `/operations/rpc/operations_current_officer_id` | operations current officer id |
| GET | `/operations/rpc/operations_distance_m` | operations distance m (read-only) |
| POST | `/operations/rpc/operations_distance_m` | operations distance m |
| GET | `/operations/rpc/operations_has_role` | operations has role (read-only) |
| POST | `/operations/rpc/operations_has_role` | operations has role |
| POST | `/operations/rpc/record_checkpoint_scan` | record checkpoint scan |
| POST | `/operations/rpc/record_gps_batch` | record gps batch |
| POST | `/operations/rpc/record_stock_movement` | record stock movement |
| POST | `/operations/rpc/record_telemetry_batch` | record telemetry batch |
| POST | `/operations/rpc/return_vehicle` | return vehicle |
| POST | `/operations/rpc/rotate_checkpoint_qr` | rotate checkpoint qr |
| POST | `/operations/rpc/set_duty_status` | set duty status |
| POST | `/operations/rpc/site_check_in` | site check in |
| POST | `/operations/rpc/site_check_out` | site check out |
| GET | `/operations/rpc/site_map_overview` | site map overview (read-only) |
| POST | `/operations/rpc/site_map_overview` | site map overview |
| POST | `/operations/rpc/start_patrol_session` | start patrol session |
| POST | `/operations/rpc/start_trip` | start trip |
| POST | `/operations/rpc/sync_offline_scans` | sync offline scans |
| GET | `/operations/rpc/tour_schedule_options` | tour schedule options (read-only) |
| POST | `/operations/rpc/tour_schedule_options` | tour schedule options |
| POST | `/operations/rpc/transfer_stock` | transfer stock |
| POST | `/operations/rpc/update_dispatch` | update dispatch |

## invoicing


| Method | Path | Summary |
| --- | --- | --- |
| DELETE | `/invoicing/billable_items` | Delete every billable items row matching the filters |
| GET | `/invoicing/billable_items` | List billable items |
| PATCH | `/invoicing/billable_items` | Update every billable items row matching the filters |
| POST | `/invoicing/billable_items` | Create billable items |
| DELETE | `/invoicing/billable_items/{id}` | Delete billable items |
| GET | `/invoicing/billable_items/{id}` | Get one billable items |
| PATCH | `/invoicing/billable_items/{id}` | Update billable items |
| DELETE | `/invoicing/billing_contracts` | Delete every billing contracts row matching the filters |
| GET | `/invoicing/billing_contracts` | List billing contracts |
| PATCH | `/invoicing/billing_contracts` | Update every billing contracts row matching the filters |
| POST | `/invoicing/billing_contracts` | Create billing contracts |
| DELETE | `/invoicing/billing_contracts/{id}` | Delete billing contracts |
| GET | `/invoicing/billing_contracts/{id}` | Get one billing contracts |
| PATCH | `/invoicing/billing_contracts/{id}` | Update billing contracts |
| DELETE | `/invoicing/billing_rates` | Delete every billing rates row matching the filters |
| GET | `/invoicing/billing_rates` | List billing rates |
| PATCH | `/invoicing/billing_rates` | Update every billing rates row matching the filters |
| POST | `/invoicing/billing_rates` | Create billing rates |
| DELETE | `/invoicing/billing_rates/{id}` | Delete billing rates |
| GET | `/invoicing/billing_rates/{id}` | Get one billing rates |
| PATCH | `/invoicing/billing_rates/{id}` | Update billing rates |
| GET | `/invoicing/client_portal_users` | List client portal users |
| GET | `/invoicing/client_portal_users/{id}` | Get one client portal users |
| DELETE | `/invoicing/invoice_lines` | Delete every invoice lines row matching the filters |
| GET | `/invoicing/invoice_lines` | List invoice lines |
| PATCH | `/invoicing/invoice_lines` | Update every invoice lines row matching the filters |
| POST | `/invoicing/invoice_lines` | Create invoice lines |
| DELETE | `/invoicing/invoice_lines/{id}` | Delete invoice lines |
| GET | `/invoicing/invoice_lines/{id}` | Get one invoice lines |
| PATCH | `/invoicing/invoice_lines/{id}` | Update invoice lines |
| GET | `/invoicing/invoice_payments` | List invoice payments |
| GET | `/invoicing/invoice_payments/{id}` | Get one invoice payments |
| GET | `/invoicing/invoices` | List invoices |
| PATCH | `/invoicing/invoices` | Update every invoices row matching the filters |
| POST | `/invoicing/invoices` | Create invoices |
| GET | `/invoicing/invoices/{id}` | Get one invoices |
| PATCH | `/invoicing/invoices/{id}` | Update invoices |
| DELETE | `/invoicing/invoicing_settings` | Delete every invoicing settings row matching the filters |
| GET | `/invoicing/invoicing_settings` | List invoicing settings |
| PATCH | `/invoicing/invoicing_settings` | Update every invoicing settings row matching the filters |
| POST | `/invoicing/invoicing_settings` | Create invoicing settings |
| DELETE | `/invoicing/invoicing_settings/{id}` | Delete invoicing settings |
| GET | `/invoicing/invoicing_settings/{id}` | Get one invoicing settings |
| PATCH | `/invoicing/invoicing_settings/{id}` | Update invoicing settings |

## invoicing · actions

Business operations — Billing contracts & rates, billable items, invoices, payments, aging, margin, client portal

| Method | Path | Summary |
| --- | --- | --- |
| GET | `/invoicing/rpc/invoicing_aging` | invoicing aging (read-only) |
| POST | `/invoicing/rpc/invoicing_aging` | invoicing aging |
| GET | `/invoicing/rpc/invoicing_can_manage` | invoicing can manage (read-only) |
| POST | `/invoicing/rpc/invoicing_can_manage` | invoicing can manage |
| GET | `/invoicing/rpc/invoicing_can_view` | invoicing can view (read-only) |
| POST | `/invoicing/rpc/invoicing_can_view` | invoicing can view |
| POST | `/invoicing/rpc/invoicing_delete_draft` | invoicing delete draft |
| POST | `/invoicing/rpc/invoicing_generate` | invoicing generate |
| GET | `/invoicing/rpc/invoicing_margin` | invoicing margin (read-only) |
| POST | `/invoicing/rpc/invoicing_margin` | invoicing margin |
| GET | `/invoicing/rpc/invoicing_portal_get` | invoicing portal get (read-only) |
| POST | `/invoicing/rpc/invoicing_portal_get` | invoicing portal get |
| POST | `/invoicing/rpc/invoicing_portal_grant` | invoicing portal grant |
| GET | `/invoicing/rpc/invoicing_portal_list` | invoicing portal list (read-only) |
| POST | `/invoicing/rpc/invoicing_portal_list` | invoicing portal list |
| POST | `/invoicing/rpc/invoicing_portal_revoke` | invoicing portal revoke |
| POST | `/invoicing/rpc/invoicing_record_payment` | invoicing record payment |
| POST | `/invoicing/rpc/invoicing_set_status` | invoicing set status |
| GET | `/invoicing/rpc/invoicing_summary` | invoicing summary (read-only) |
| POST | `/invoicing/rpc/invoicing_summary` | invoicing summary |

## recruitment


| Method | Path | Summary |
| --- | --- | --- |
| DELETE | `/recruitment/application_assessments` | Delete every application assessments row matching the filters |
| GET | `/recruitment/application_assessments` | List application assessments |
| PATCH | `/recruitment/application_assessments` | Update every application assessments row matching the filters |
| POST | `/recruitment/application_assessments` | Create application assessments |
| DELETE | `/recruitment/application_assessments/{id}` | Delete application assessments |
| GET | `/recruitment/application_assessments/{id}` | Get one application assessments |
| PATCH | `/recruitment/application_assessments/{id}` | Update application assessments |
| GET | `/recruitment/application_checks` | List application checks |
| PATCH | `/recruitment/application_checks` | Update every application checks row matching the filters |
| GET | `/recruitment/application_checks/{id}` | Get one application checks |
| PATCH | `/recruitment/application_checks/{id}` | Update application checks |
| DELETE | `/recruitment/application_notes` | Delete every application notes row matching the filters |
| GET | `/recruitment/application_notes` | List application notes |
| PATCH | `/recruitment/application_notes` | Update every application notes row matching the filters |
| POST | `/recruitment/application_notes` | Create application notes |
| DELETE | `/recruitment/application_notes/{id}` | Delete application notes |
| GET | `/recruitment/application_notes/{id}` | Get one application notes |
| PATCH | `/recruitment/application_notes/{id}` | Update application notes |
| GET | `/recruitment/application_stage_history` | List application stage history |
| GET | `/recruitment/application_stage_history/{id}` | Get one application stage history |
| GET | `/recruitment/applications` | List applications |
| GET | `/recruitment/applications/{id}` | Get one applications |
| GET | `/recruitment/candidates` | List candidates |
| PATCH | `/recruitment/candidates` | Update every candidates row matching the filters |
| POST | `/recruitment/candidates` | Create candidates |
| GET | `/recruitment/candidates/{id}` | Get one candidates |
| PATCH | `/recruitment/candidates/{id}` | Update candidates |
| GET | `/recruitment/interview_interviewers` | List interview interviewers |
| GET | `/recruitment/interview_scorecards` | List interview scorecards |
| GET | `/recruitment/interview_scorecards/{id}` | Get one interview scorecards |
| GET | `/recruitment/interviews` | List interviews |
| GET | `/recruitment/interviews/{id}` | Get one interviews |
| GET | `/recruitment/job_openings` | List job openings |
| PATCH | `/recruitment/job_openings` | Update every job openings row matching the filters |
| POST | `/recruitment/job_openings` | Create job openings |
| GET | `/recruitment/job_openings/{id}` | Get one job openings |
| PATCH | `/recruitment/job_openings/{id}` | Update job openings |
| GET | `/recruitment/offers` | List offers |
| PATCH | `/recruitment/offers` | Update every offers row matching the filters |
| POST | `/recruitment/offers` | Create offers |
| GET | `/recruitment/offers/{id}` | Get one offers |
| PATCH | `/recruitment/offers/{id}` | Update offers |
| GET | `/recruitment/recruitment_application_scores` | List recruitment application scores |
| GET | `/recruitment/recruitment_eeo` | List recruitment eeo |
| GET | `/recruitment/recruitment_eeo/{id}` | Get one recruitment eeo |

## recruitment · actions

Business operations — Job openings, candidates, applications, pipeline, interviews & scorecards, offers, checks, EEO

| Method | Path | Summary |
| --- | --- | --- |
| POST | `/recruitment/rpc/recruitment_add_applicant` | recruitment add applicant |
| POST | `/recruitment/rpc/recruitment_anonymize_candidate` | recruitment anonymize candidate |
| POST | `/recruitment/rpc/recruitment_apply` | recruitment apply |
| GET | `/recruitment/rpc/recruitment_can_manage` | recruitment can manage (read-only) |
| POST | `/recruitment/rpc/recruitment_can_manage` | recruitment can manage |
| GET | `/recruitment/rpc/recruitment_can_money` | recruitment can money (read-only) |
| POST | `/recruitment/rpc/recruitment_can_money` | recruitment can money |
| GET | `/recruitment/rpc/recruitment_can_view` | recruitment can view (read-only) |
| POST | `/recruitment/rpc/recruitment_can_view` | recruitment can view |
| GET | `/recruitment/rpc/recruitment_eeo_recorded` | recruitment eeo recorded (read-only) |
| POST | `/recruitment/rpc/recruitment_eeo_recorded` | recruitment eeo recorded |
| GET | `/recruitment/rpc/recruitment_eeo_summary` | recruitment eeo summary (read-only) |
| POST | `/recruitment/rpc/recruitment_eeo_summary` | recruitment eeo summary |
| GET | `/recruitment/rpc/recruitment_find_candidate` | recruitment find candidate (read-only) |
| POST | `/recruitment/rpc/recruitment_find_candidate` | recruitment find candidate |
| POST | `/recruitment/rpc/recruitment_hire` | recruitment hire |
| GET | `/recruitment/rpc/recruitment_internal` | recruitment internal (read-only) |
| POST | `/recruitment/rpc/recruitment_internal` | recruitment internal |
| POST | `/recruitment/rpc/recruitment_interview_status` | recruitment interview status |
| POST | `/recruitment/rpc/recruitment_move_stage` | recruitment move stage |
| POST | `/recruitment/rpc/recruitment_offer_status` | recruitment offer status |
| POST | `/recruitment/rpc/recruitment_opening_status` | recruitment opening status |
| POST | `/recruitment/rpc/recruitment_purge_old` | recruitment purge old |
| POST | `/recruitment/rpc/recruitment_record_eeo` | recruitment record eeo |
| GET | `/recruitment/rpc/recruitment_report` | recruitment report (read-only) |
| POST | `/recruitment/rpc/recruitment_report` | recruitment report |
| POST | `/recruitment/rpc/recruitment_schedule_interview` | recruitment schedule interview |
| POST | `/recruitment/rpc/recruitment_set_fcra` | recruitment set fcra |
| POST | `/recruitment/rpc/recruitment_submit_scorecard` | recruitment submit scorecard |
| GET | `/recruitment/rpc/recruitment_summary` | recruitment summary (read-only) |
| POST | `/recruitment/rpc/recruitment_summary` | recruitment summary |

## learning


| Method | Path | Summary |
| --- | --- | --- |
| GET | `/learning/learning_certificates` | List learning certificates |
| GET | `/learning/learning_certificates/{id}` | Get one learning certificates |
| DELETE | `/learning/learning_courses` | Delete every learning courses row matching the filters |
| GET | `/learning/learning_courses` | List learning courses |
| PATCH | `/learning/learning_courses` | Update every learning courses row matching the filters |
| POST | `/learning/learning_courses` | Create learning courses |
| DELETE | `/learning/learning_courses/{id}` | Delete learning courses |
| GET | `/learning/learning_courses/{id}` | Get one learning courses |
| PATCH | `/learning/learning_courses/{id}` | Update learning courses |
| DELETE | `/learning/learning_enrollments` | Delete every learning enrollments row matching the filters |
| GET | `/learning/learning_enrollments` | List learning enrollments |
| DELETE | `/learning/learning_enrollments/{id}` | Delete learning enrollments |
| GET | `/learning/learning_enrollments/{id}` | Get one learning enrollments |
| GET | `/learning/learning_lesson_progress` | List learning lesson progress |
| GET | `/learning/learning_lesson_progress/{id}` | Get one learning lesson progress |
| DELETE | `/learning/learning_lessons` | Delete every learning lessons row matching the filters |
| GET | `/learning/learning_lessons` | List learning lessons |
| PATCH | `/learning/learning_lessons` | Update every learning lessons row matching the filters |
| POST | `/learning/learning_lessons` | Create learning lessons |
| DELETE | `/learning/learning_lessons/{id}` | Delete learning lessons |
| GET | `/learning/learning_lessons/{id}` | Get one learning lessons |
| PATCH | `/learning/learning_lessons/{id}` | Update learning lessons |
| DELETE | `/learning/learning_rules` | Delete every learning rules row matching the filters |
| GET | `/learning/learning_rules` | List learning rules |
| PATCH | `/learning/learning_rules` | Update every learning rules row matching the filters |
| POST | `/learning/learning_rules` | Create learning rules |
| DELETE | `/learning/learning_rules/{id}` | Delete learning rules |
| GET | `/learning/learning_rules/{id}` | Get one learning rules |
| PATCH | `/learning/learning_rules/{id}` | Update learning rules |

## learning · actions

Business operations — Courses, lessons, enrollments, progress, certificates, assignment rules

| Method | Path | Summary |
| --- | --- | --- |
| POST | `/learning/rpc/learning_assign_course` | learning assign course |
| POST | `/learning/rpc/learning_complete_lesson` | learning complete lesson |
| POST | `/learning/rpc/learning_course_assessment` | learning course assessment |
| POST | `/learning/rpc/learning_enroll_self` | learning enroll self |
| GET | `/learning/rpc/learning_preview_rule` | learning preview rule (read-only) |
| POST | `/learning/rpc/learning_preview_rule` | learning preview rule |
| POST | `/learning/rpc/learning_run_rules_now` | learning run rules now |

## assessments


| Method | Path | Summary |
| --- | --- | --- |
| GET | `/assessments/assessment_answer_keys` | List assessment answer keys |
| GET | `/assessments/assessment_answer_keys/{id}` | Get one assessment answer keys |
| GET | `/assessments/assessment_answers` | List assessment answers |
| GET | `/assessments/assessment_answers/{id}` | Get one assessment answers |
| GET | `/assessments/assessment_options` | List assessment options |
| GET | `/assessments/assessment_options/{id}` | Get one assessment options |
| GET | `/assessments/assessment_questions` | List assessment questions |
| GET | `/assessments/assessment_questions/{id}` | Get one assessment questions |
| GET | `/assessments/assessment_submissions` | List assessment submissions |
| GET | `/assessments/assessment_submissions/{id}` | Get one assessment submissions |
| DELETE | `/assessments/assessments` | Delete every assessments row matching the filters |
| GET | `/assessments/assessments` | List assessments |
| PATCH | `/assessments/assessments` | Update every assessments row matching the filters |
| POST | `/assessments/assessments` | Create assessments |
| DELETE | `/assessments/assessments/{id}` | Delete assessments |
| GET | `/assessments/assessments/{id}` | Get one assessments |
| PATCH | `/assessments/assessments/{id}` | Update assessments |

## assessments · actions

Business operations — Assessment forms, questions, submissions, grading

| Method | Path | Summary |
| --- | --- | --- |
| POST | `/assessments/rpc/assessment_admin_list` | assessment admin list |
| POST | `/assessments/rpc/assessment_definition` | assessment definition |
| POST | `/assessments/rpc/assessment_duplicate` | assessment duplicate |
| POST | `/assessments/rpc/assessment_get_result` | assessment get result |
| POST | `/assessments/rpc/assessment_grade` | assessment grade |
| POST | `/assessments/rpc/assessment_my_list` | assessment my list |
| POST | `/assessments/rpc/assessment_save_definition` | assessment save definition |
| POST | `/assessments/rpc/assessment_save_draft` | assessment save draft |
| GET | `/assessments/rpc/assessment_staff` | assessment staff (read-only) |
| POST | `/assessments/rpc/assessment_staff` | assessment staff |
| POST | `/assessments/rpc/assessment_start` | assessment start |
| POST | `/assessments/rpc/assessment_submit` | assessment submit |

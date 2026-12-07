# AppPass implementation plan

| Workstream | Deliverable | Check |
| --- | --- | --- |
| Heroku integration | Bouncer sessions, stable team identity, paginated inventory, collaborator adapter | Contract tests and review of the documented API |
| Access lifecycle | PostgreSQL request and grant state, approval locks, permission delta, outbox, reconciliation | Unit and integration tests for verification, failures, and concurrent actions |
| Product screens | Apps, My Access, approval, audit, and settings | Playwright requester and approver journeys, keyboard and mobile checks |
| Release | Local demo, worker, Heroku process definitions, operating instructions | Dependency and security review, database migrations, and live smoke test when team credentials are available |

The managed team is `joew-test`. Heroku app deletion replaces the draft PRD's archived-app flow. Verified deletion terminates the grant as `app_deleted`, and ambiguous or unsafe targets remain visible for reconciliation.

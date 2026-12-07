# AppPass

**Independent proof of concept for demos only. Heroku has given no endorsement.** Use it with disposable test apps.

AppPass lets members of one Heroku team request temporary app permissions. A teammate approves the request, and a worker verifies both the grant and its removal at expiry.

## Run locally

Install Ruby 4.0.10 and Bundler, then start PostgreSQL. Use a local PostgreSQL account that can create databases, or set `DATABASE_URL` for an existing local database.

```sh
bundle install
bin/dev
```

Open [localhost:3000](http://localhost:3000). Sign in as the requester and ask for three minutes of access to `jit-demo-production`. In a separate browser profile, sign in as the approver and approve it. The demo simulates Heroku permissions locally and skips Slack delivery.

## Run on Heroku

1. Create a dedicated Cedar app in a disposable Heroku team. Select the Ruby buildpack, add Heroku Postgres, and enable runtime dyno metadata with `heroku labs:enable runtime-dyno-metadata --app YOUR_APP`.
2. Register a Heroku OAuth client with `https://YOUR_APP_HOST/auth/heroku/callback`. Users sign in with their personal Heroku accounts through identity-only Bouncer OAuth.
3. Set the config vars in [.env.example](.env.example). Set `APPPASS_DEMO=false`, `HEROKU_TEAM` to your team, `APPPASS_BASE_URL` to your HTTPS origin, and `APPPASS_HEROKU_APP_ID` to the app UUID. Set the OAuth client ID and secret, two separately generated secrets from `openssl rand -hex 32`, and a comma-separated `APPROVER_EMAILS` list of team members. Set `REQUESTS_ENABLED=false` during setup.
4. Set `HEROKU_TEAM_AUTH_TOKEN` and its ISO 8601 expiration in `HEROKU_TEAM_AUTH_EXPIRES_AT`. Use an expiring team-owned authorization. In testing, roster reads required the broader `global` scope. Set `SLACK_WEBHOOK_URL` if you want approval messages in Slack.
5. From a Git checkout, deploy and start both processes.

   ```sh
   heroku git:remote --app YOUR_APP
   git push heroku HEAD:main
   heroku ps:scale web=1:Basic worker=1:Basic --app YOUR_APP
   ```

   Confirm that sign-in and inventory work, the AppPass deployment is marked protected, and Settings shows a current worker heartbeat. Then turn on new requests in AppPass Settings. Use two accounts and a disposable app for a live grant test. Set `ENABLE_DEMO_DURATION=true` for a three-minute option.

## Tests

Install Node.js and npm for the browser tests.

```sh
RAILS_ENV=test bin/rails db:prepare
bin/rails test
npm ci
npx playwright install chromium
npm run test:e2e
```

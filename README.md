# gh-actions

Shared GitHub Actions for MyFriendBen's repositories, and the scripts behind them.

This repo is public so that every MyFriendBen repo, public or private, can use the
actions. Nothing secret belongs here.

## AWS deploy actions

| Action | What it does | Script it runs |
|---|---|---|
| `aws-ecs-deploy` | Builds the repo with Cloud Native Buildpacks, pushes the image to ECR, optionally runs a release command, rolls out the ECS services | `scripts/deploy-service.sh` |
| `aws-ecs-run-task` | Runs a one-off command in a service's task definition, like `heroku run` | `scripts/run-task.sh` |
| `aws-static-site-deploy` | Uploads a built single-page app to S3 and invalidates CloudFront | `scripts/deploy-static-site.sh` |

Each action is a thin wrapper: the logic is in `scripts/`. The `infra` repo's
`scripts/deploy-service.sh`, `run-task.sh` and `deploy-frontend.sh` call the same
scripts, so a deploy from a laptop and a deploy from GitHub Actions run the same code.

### What a workflow needs

The `infra` repo's `scripts/configure-github-deploy.sh` creates a GitHub environment
(`aws-staging`, `aws-production`) in each application repo and sets three variables
on it: `AWS_DEPLOY_ROLE_ARN`, `AWS_REGION` and `AWS_DEPLOY_CONFIG`. A deploy job
declares the environment, assumes the role through OIDC, and hands the config to the
action:

```yaml
jobs:
  deploy:
    runs-on: ubuntu-latest
    environment: aws-staging
    permissions:
      id-token: write   # to request the OIDC token
      contents: read
    steps:
      - uses: actions/checkout@v4

      - uses: aws-actions/configure-aws-credentials@v4
        with:
          role-to-assume: ${{ vars.AWS_DEPLOY_ROLE_ARN }}
          aws-region: ${{ vars.AWS_REGION }}

      - uses: MyFriendBen/gh-actions/aws-ecs-deploy@main
        with:
          deploy-config: ${{ vars.AWS_DEPLOY_CONFIG }}
          image-repository: benefits-api
          release-task: benefits-api-ops
          release-command: bash bin/release.sh

      - uses: MyFriendBen/gh-actions/aws-ecs-run-task@main
        with:
          deploy-config: ${{ vars.AWS_DEPLOY_CONFIG }}
          service: benefits-api-ops
          command: python manage.py sync_feature_flags
```

A static site builds first, then publishes:

```yaml
      - run: npm ci && npm run build
      - uses: MyFriendBen/gh-actions/aws-static-site-deploy@main
        with:
          deploy-config: ${{ vars.AWS_DEPLOY_CONFIG }}
          site: screener
          build-dir: build
          immutable-dir: static   # assets for Vite
```

### Build-time settings for images

If the application repo has `.github/aws-build.env` (`KEY=value` lines), it is passed
to the build. Use it for placeholders the build needs, such as settings that
`collectstatic` imports. Nothing in it is kept in the image. For a build-time value
that is secret, set it in the step's `env` from a GitHub secret and name it in the
action's `build-env-vars` input.

### The deploy config

The scripts read `MFB_DEPLOY_CONFIG`, a JSON document of names and IDs produced from
the `infra` repo's Terraform outputs. Its shape is documented at the top of
`scripts/lib/common.sh`.

### Changing these actions

Workflows use `@main`, so a change here takes effect on the next deploy of every repo.
Test it first, in two steps:

1. **Build check (automatic).** `.github/workflows/build-check.yml` builds
   `test/sample-app` with `aws-ecs-deploy` in build-only mode and runs the image. It
   uses no AWS. It runs on every pull request here, and once a day on `main` so that a
   new runner image or builder that breaks the build shows up here first.
2. **A real staging deploy from the branch.** In an application repo whose staging
   workflow has the inputs (see below), open Actions, choose "AWS Deploy to Staging",
   "Run workflow", and set "gh-actions ref" to your branch. Tick "Rebuild" when the
   change affects the build: every commit on `main` is already in ECR, and without it
   the build is skipped.

The environments only deploy from `main`, so pointing a branch of an application repo
at `aws-ecs-deploy@<branch>` does not work. The staging workflow takes the ref as an
input instead, checks this repo out at it, and runs the action from the checkout:

```yaml
      - uses: actions/checkout@v7
        with:
          path: app
          persist-credentials: false

      - uses: actions/checkout@v7
        with:
          repository: MyFriendBen/gh-actions
          ref: ${{ inputs.gh-actions-ref }}   # default: main
          path: gh-actions
          persist-credentials: false

      # ...sign in to AWS...

      - uses: ./gh-actions/aws-ecs-deploy
        with:
          deploy-config: ${{ vars.AWS_DEPLOY_CONFIG }}
          image-repository: ai-service
          source-path: app
          rebuild: ${{ inputs.rebuild }}
```

The application is checked out into `app` so that the `gh-actions` checkout is not
part of what gets built.

## Terraform

| Action | What it does | Script it runs |
|---|---|---|
| `terraform` | Plans a Terraform root module, shows the plan in the job summary, and with `apply: true` applies exactly that plan | `scripts/terraform-plan-apply.sh` |

The job signs in to AWS first (`aws-actions/configure-aws-credentials`) with a role
that can read the state and manage the module's resources. The `infra` repo's
`Terraform` workflow uses it; see that repo's README, "Terraform from GitHub Actions".

```yaml
- uses: MyFriendBen/gh-actions/terraform@main
  with:
    working-directory: envs/staging
    apply: true
```

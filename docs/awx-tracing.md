# Tracing AWX jobs and workflows with OpenTelemetry

This guide covers how to get OpenTelemetry traces out of AWX (or Ansible
Automation Platform) jobs and workflows with this Execution Environment. It
also shows how to link those traces to the system that launched the job
(Jenkins, Rundeck, another AWX) and to the systems the job calls next.

The goal is to follow a single flow across systems and see where it stalls or
fails:

```
Jenkins / Rundeck ──► AWX job or workflow ──► API / Jenkins / another AWX job
   caller span          playbook root span        downstream spans
                         └─ one span per task per host
```

All of this comes from the `jdc_opentelemetry` callback
(`files/callback/jdc_opentelemetry.py`). It loads automatically, so you don't
need to change `ansible.cfg` or `callbacks_enabled`. The README has the full
reference; this page is the AWX walkthrough.

## 1. Turn tracing on for AWX jobs

1. **Add the Execution Environment.** In *Administration → Execution
   Environments*, add `ghcr.io/jvzantvoort/jdc-execution-engine:<version>`.
   Then select it on your job templates, or make it the organization default.

2. **Point it at a collector.** Tracing switches on as soon as an OTLP
   endpoint is set. You can set it in either of two places:

   - **Globally:** in *Settings → Jobs → Extra Environment Variables*
     (`AWX_TASK_ENV`):

     ```json
     {
       "OTEL_EXPORTER_OTLP_ENDPOINT": "http://otel-collector.example.com:4317",
       "OTEL_SERVICE_NAME": "awx-prod",
       "OTEL_RESOURCE_ATTRIBUTES": "deployment.environment=prod"
     }
     ```

   - **Per job template, with a secret auth header:** create a custom
     credential type and attach a credential of that type to the templates
     you want traced. This keeps the token out of plain settings.

     *Input configuration:*

     ```yaml
     fields:
       - id: endpoint
         type: string
         label: OTLP endpoint
       - id: headers
         type: string
         label: OTLP headers (e.g. authorization=Bearer <token>)
         secret: true
     required: [endpoint]
     ```

     *Injector configuration:*

     ```yaml
     env:
       OTEL_EXPORTER_OTLP_ENDPOINT: "{{ endpoint }}"
       OTEL_EXPORTER_OTLP_HEADERS: "{{ headers }}"
     ```

   Use port 4317 for gRPC (the default). For OTLP over HTTP, use port 4318 and
   also set `OTEL_EXPORTER_OTLP_TRACES_PROTOCOL=http/protobuf`.

3. **Run a job.** Each job now exports one trace: a root span for the playbook
   and a span per task per host. If the collector is unreachable the job still
   succeeds. The only effects are a `Failed to export traces` message and a few
   extra seconds at the end of the run.

Privacy defaults: spans include task names, modules, hosts, status and timing.
They do **not** include task arguments or results. To include results, set
`ANSIBLE_OPENTELEMETRY_DISABLE_LOGS=false`; tasks with `no_log: true` stay
censored.

Don't also enable `community.general.opentelemetry`, or every job is traced
twice.

## 2. Find a job's trace (and the other way round)

The callback adds AWX resource attributes to every trace:

| Attribute | Source | Example |
|-----------|--------|---------|
| `awx.job.id` | `JOB_ID` env (set by AWX) | `4242` |
| `awx.job.url` | `AWX_HOST` + `JOB_ID` | `https://awx.example.com/#/jobs/playbook/4242/output` |
| `awx.workflow_job.id` | `awx_workflow_job_id` extra var | `4240`, only for jobs inside a workflow |
| `awx.workflow_job.name` | `awx_workflow_job_name` extra var | `Release web` |
| `awx.job_template.name` | `awx_job_template_name` extra var | `deploy-web` |
| `awx.job.launch_type` | `awx_job_launch_type` extra var | `manual`, `workflow`, `scheduled`, ... |
| `flow.id` | `flow_id` extra var (you pass it) | `CHG0042` |

AWX sets the `awx_*` extra vars itself, so you don't need to configure
anything. An attribute is only added when its source is present and not empty.
A value you set yourself in `OTEL_RESOURCE_ATTRIBUTES` takes precedence.

Some useful searches:

- Jaeger: `awx.job.id=4242`. Tempo: `{ resource.awx.job.id = "4242" }`
- Every job of one workflow run: `awx.workflow_job.id=4240`
- Everything belonging to one business flow, across systems and traces:
  `flow.id=CHG0042`

## 3. Link the job to the caller's trace (inbound)

AWX can't set an environment variable per launch, so a caller can't pass a
`TRACEPARENT` env var into a job. Instead, the caller passes its
[W3C trace context](https://www.w3.org/TR/trace-context/) as the
**`traceparent` extra var**. The playbook's root span then becomes a child of
the caller's span, in the same trace.

### Let the template accept the extra var

AWX drops extra vars that a template doesn't accept. On the **job template**
or **workflow job template** that the caller launches, do one of the
following:

- enable **Prompt on launch** for *Variables*, or
- add a **survey** with an optional text question whose variable name is
  `traceparent`, and optionally `tracestate` and `flow_id`.

With a workflow, set this on the workflow job template. Workflow extra vars
are passed to every node, so every job in the workflow joins the caller's
trace and gets the same `flow.id`.

### Rules the callback applies

- **Precedence:** extra var `traceparent` > env `TRACEPARENT` > none (a new
  trace).
- **Format:** `00-<32 hex trace id>-<16 hex span id>-<2 hex flags>`, and
  neither ID may be all zeros. An invalid value is ignored and the job output
  shows a warning (`jdc_opentelemetry: ignoring invalid traceparent in extra
  var 'traceparent'`). The callback then falls back to `TRACEPARENT`, if set.
  A bad value never fails the job.
- `tracestate` is passed along with `traceparent` when given.
- If the name `traceparent` is already used in your playbooks, set
  `ANSIBLE_OPENTELEMETRY_TRACEPARENT_VAR=<other_name>` in the job environment.
- The context is fixed when the first play starts. One playbook run is one
  trace.

### Always launch with `--monitor` / `wait: true`

When the caller waits for the job, the caller's span covers the whole job,
including time spent in the queue. A job that queues for a long time, hangs or
fails then shows up as a long or failed caller span, even if Ansible never
exported anything (see [Limitations](#limitations)). Without waiting, the
caller's span ends milliseconds after the launch and tells you nothing.

### Jenkins

The [OpenTelemetry plugin](https://plugins.jenkins.io/opentelemetry/) sets
`TRACEPARENT` in `sh` steps to the current step's span:

```groovy
stage('Deploy') {
  steps {
    withCredentials([string(credentialsId: 'awx-token', variable: 'CONTROLLER_OAUTH_TOKEN')]) {
      sh '''
        export CONTROLLER_HOST=https://awx.example.com
        awx job_templates launch 42 --monitor \
          --extra_vars "{traceparent: $TRACEPARENT, flow_id: $BUILD_TAG}"
      '''
    }
  }
}
```

For a workflow, use `awx workflow_job_templates launch <id> --monitor ...`.

### Rundeck

Rundeck has no built-in tracing. Wrap the step in
[otel-cli](https://github.com/equinix-labs/otel-cli), which opens a span and
exports its `TRACEPARENT` to the command it runs:

```bash
export OTEL_EXPORTER_OTLP_ENDPOINT=http://otel-collector.example.com:4317
otel-cli exec --service rundeck --name "deploy @job.name@" -- \
  sh -c 'awx job_templates launch 42 --monitor \
    --extra_vars "{traceparent: $TRACEPARENT, flow_id: rundeck-@job.execid@}"'
```

Keep the single quotes: `$TRACEPARENT` must be expanded by the shell that
otel-cli starts, not by the step's own shell.

### Any other caller

Anything that can call the AWX API can do the same. Put the context in
`extra_vars` of `POST /api/v2/job_templates/<id>/launch/` (or
`/workflow_job_templates/<id>/launch/`), then poll the job until it finishes:

```json
{"extra_vars": {"traceparent": "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01",
                "flow_id": "CHG0042"}}
```

## 4. Pass the trace on from a job (outbound)

While tracing is on, the callback sets the `JDC_TRACEPARENT` environment
variable on the controller before the first task runs. Its value is the trace
context of the playbook's root span. Tasks read it with
`lookup('env', 'JDC_TRACEPARENT')` and pass it to whatever they call:

```yaml
- name: Call an API within this trace
  ansible.builtin.uri:
    url: https://api.example.com/deployments
    method: POST
    headers:
      traceparent: "{{ lookup('env', 'JDC_TRACEPARENT') }}"
    body_format: json
    body: {app: web}

- name: Launch the next job template within this trace
  awx.awx.job_launch:            # the awx.awx collection is not in this image
    name: deploy-db
    extra_vars:
      traceparent: "{{ lookup('env', 'JDC_TRACEPARENT') }}"
      flow_id: "{{ flow_id | default('') }}"
    wait: true                   # so this task's time covers the child job
```

A Jenkins job triggered from Ansible can take the context as a build
parameter, for example to pass to `otel-cli`.

When tracing is off, `JDC_TRACEPARENT` is unset (an inherited value is
cleared too) and the lookup returns `''`. An empty `traceparent` is ignored by
this image and by standard OpenTelemetry propagators, so the same playbook
works with and without tracing.

Downstream spans become children of the playbook's **root span**, not of the
task that made the call. Task spans only get their IDs when the trace is
built at the end of the run.

## 5. Workflows: putting it together

```
caller span (Jenkins, --monitor)          ← covers the whole workflow
├── job "build"   (root span + tasks)     awx.workflow_job.id=4240
├── job "deploy"  (root span + tasks)     awx.workflow_job.id=4240
│   └── API call / child AWX job          via JDC_TRACEPARENT
└── job "verify"  (root span + tasks)     awx.workflow_job.id=4240
```

Checklist:

1. The EE is set on every job template in the workflow, and the OTLP endpoint
   is available to all of them (global setting or credential on each
   template).
2. The **workflow job template** accepts `traceparent` (Prompt on launch or a
   survey).
3. The caller launches the workflow with `--monitor` / `wait: true` and passes
   `traceparent` and optionally `flow_id`.
4. Playbooks that call other systems forward `JDC_TRACEPARENT`.

AWX doesn't create a span for the workflow itself. Each node is a separate job
whose root span is a direct child of the caller's span, so nodes appear as
siblings, ordered by time. Use `awx.workflow_job.id` to group them. With
`--monitor`, the caller's span acts as the workflow span.

## 6. Hung and killed jobs: streaming task spans

By default the whole trace is built and exported at the end of the run. A job
whose tasks **fail** still gets there, so it exports its trace normally, with
the failed tasks marked ERROR. A run stopped by SIGTERM or SIGINT also
exports what it has so far (see the README, *When spans are exported*).

AWX is different: when you cancel a job, or it hits its job timeout,
ansible-runner sends **SIGKILL** to the playbook. Nothing can run after that,
so without streaming a job that is cancelled, or hangs until its timeout,
would export **nothing**. That's why AWX jobs **stream task spans by
default**: each task's span is exported as soon as the task finishes on a
host. The callback recognises an AWX job by the `JOB_ID` and `AWX_HOST`
variables AWX sets.

The last exported span then shows how far the job got. To turn streaming off,
set this next to the other `OTEL_*` variables:

```json
{"ANSIBLE_OPENTELEMETRY_STREAM_SPANS": "false"}
```

Things to know:

- The root span is still exported only at the end. For a killed job, the task
  spans are in the right trace but point to a missing parent, which trace
  viewers flag.
- Spans are sent in batches every `OTEL_BSP_SCHEDULE_DELAY` ms (1000 by
  default here). A SIGKILL loses at most the last batch.
- If streaming fails, the callback logs a warning and exports the remaining
  spans at the end, as without streaming.
- With an unreachable collector the job still succeeds, but the end of the
  run waits for the export timeout (`OTEL_EXPORTER_OTLP_TIMEOUT`, 5s) once
  more.

## Limitations

- **Killed jobs have no root span**: a job that AWX cancels or ends on
  timeout (SIGKILL) leaves the spans of the tasks that finished, but no root
  span and no span for the task that was running. With streaming turned off
  it leaves no spans at all. Failed jobs are not affected. Launching with `--monitor` / `wait: true` still makes
  the stall visible from the caller's side.
- **No workflow span:** workflow nodes are siblings under the caller's span.
  Group them with `awx.workflow_job.id`.
- **Downstream systems must accept `traceparent`** (W3C Trace Context) to
  join the trace. For systems that don't, pass `flow_id`, log it there, and
  correlate on `flow.id`.
- **Downstream spans hang off the root span**, not off the calling task.
- **One trace per playbook run**: only the first play's extra vars count.

## Troubleshooting

| Symptom | Check |
|---------|-------|
| No trace at all | Is `OTEL_EXPORTER_OTLP_ENDPOINT` set in the job's environment, and can the execution node or container group pod reach it? At verbosity 3 (`-vvv`) the job output shows `jdc_opentelemetry: tracing off ...` when no endpoint is set. |
| `Failed to export traces` in the output | Endpoint, port or protocol mismatch (4317 = `grpc`, 4318 = `http/protobuf`), TLS (`https://`), or a missing auth header. |
| Job is a separate trace, not under the caller | The template doesn't accept the extra var (enable Prompt on launch or add a survey field), or the job output shows `ignoring invalid traceparent`. |
| Every task appears twice | `community.general.opentelemetry` is enabled as well; remove it from `callbacks_enabled`. |
| `awx.workflow_job.*` missing | Expected for jobs launched outside a workflow. |
| Downstream system starts its own trace | It doesn't read `traceparent`, or it doesn't get it: check that the task sends `lookup('env', 'JDC_TRACEPARENT')`. Fall back to `flow_id`. |

## Variables at a glance

| Name | Kind | Default | Purpose |
|------|------|---------|---------|
| `OTEL_EXPORTER_OTLP_ENDPOINT` | env | – | Collector endpoint; turns tracing on |
| `OTEL_EXPORTER_OTLP_HEADERS` | env | – | Auth headers (use a credential) |
| `OTEL_EXPORTER_OTLP_TRACES_PROTOCOL` | env | `grpc` | `grpc` or `http/protobuf` |
| `OTEL_SERVICE_NAME` | env | `ansible` | `service.name` |
| `OTEL_RESOURCE_ATTRIBUTES` | env | – | Extra resource attributes; win over the AWX ones |
| `ANSIBLE_OPENTELEMETRY_ENABLED` | env | `auto` | `auto` / `true` / `false` |
| `ANSIBLE_OPENTELEMETRY_STREAM_SPANS` | env | `auto` (on for AWX jobs) | Export task spans as they finish; `false` turns it off |
| `ANSIBLE_OPENTELEMETRY_TRACEPARENT_VAR` | env | `traceparent` | Name of the inbound extra var |
| `TRACEPARENT` | env | – | Parent context, if no extra var is given |
| `traceparent` | extra var | – | Parent context from the caller |
| `tracestate` | extra var | – | W3C tracestate, passed along with `traceparent` |
| `flow_id` | extra var | – | Business correlation ID → `flow.id` |
| `JDC_TRACEPARENT` | env, set by the callback | – | Root span's context, for tasks to pass on |

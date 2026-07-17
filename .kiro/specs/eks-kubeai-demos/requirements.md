# Requirements Document

## Introduction

This feature delivers two live demos for a KubeAI tech talk, both running on Amazon EKS and driven entirely by scripts (no CI/CD pipeline in this phase). The goal is end-to-end runnable demos suitable for live presentation, with idempotent setup, clean teardown, and a screenshot fallback plan.

Demo 1 ("Deploy an App on EKS") shows the declarative Kubernetes loop by deploying a real multi-tier application (frontend + API + datastore) via `kubectl`, within a 4-minute time budget.

Demo 2 ("Serve a Model on EKS") is the showcase: an inference stack running llama.cpp (llama-server) on a Karpenter-provisioned inference node, serving an open-weight model through an OpenAI-compatible endpoint fronted by an Application Load Balancer, with a chat UI that includes a live metrics panel (time-to-first-token, token throughput), CloudWatch Container Insights observability, and Karpenter provisioning inference nodes on demand and scaling to zero when idle. Model weights are stored in Amazon S3 and streamed into memory. Demo 2 has a 5-minute time budget.

Cost control (inference-node scale-to-zero, full teardown) and live-demo resilience (idempotency, health checks, fallback screenshots) are first-class concerns.

## Glossary

- **EKS_Cluster**: The Amazon EKS Kubernetes cluster that hosts both demos.
- **Cluster_Provisioner**: The script(s) responsible for creating, configuring, and destroying the EKS_Cluster and its supporting AWS resources.
- **Demo_App**: The multi-tier application deployed in Demo 1, consisting of a frontend container, a backend API container, and a stateful datastore container (database or cache).
- **Demo_App_Frontend**: The user-facing web UI component of the Demo_App.
- **Demo_App_API**: The backend API component of the Demo_App that the Demo_App_Frontend calls.
- **Demo_App_Datastore**: The database or cache component that persists or caches state for the Demo_App_API.
- **Inference_Stack**: The full set of components deployed for Demo 2 (Model_Server, Chat_UI, Metrics_Stack, Autoscaler, and supporting AWS resources).
- **Model_Server**: The llama.cpp (llama-server) Deployment that loads model weights and exposes an OpenAI-compatible inference API on a dedicated inference node.
- **Model_Weights_Store**: The Amazon S3 bucket that holds the open-weight model artifacts consumed by the Model_Server.
- **Chat_UI**: The browser-accessible chat interface that calls the OpenAI-compatible endpoint served by the Model_Server.
- **Inference_Endpoint**: The stable HTTP endpoint (Kubernetes Service + AWS Application Load Balancer) that routes traffic to the Model_Server.
- **Metrics_Stack**: The observability layer: CloudWatch Container Insights for cluster metrics, plus the Model_Server stats endpoint and the Chat_UI live stats panel that visualize latency and throughput metrics.
- **Autoscaler**: Karpenter, responsible for provisioning inference nodes on demand and scaling them to zero when idle.
- **Deploy_Scripts**: The set of shell scripts that install, configure, and start Demo_App and Inference_Stack components on the EKS_Cluster.
- **Teardown_Scripts**: The set of shell scripts that remove all demo workloads and destroy AWS resources created for the demos.
- **Fallback_Assets**: A directory of screenshots and short recordings captured from a successful dry run, used to continue the presentation if a live step fails.
- **Time_To_First_Token**: The elapsed time from an inference request reaching the Model_Server to the first response token being emitted.
- **Cold_Start_Time**: The elapsed time from the first inference request arriving at the Inference_Endpoint (with no inference nodes running) to the first response token being returned to the client.

## Requirements

### Requirement 1: EKS Cluster Provisioning

**User Story:** As a presenter, I want to create an EKS cluster from a single script, so that I can prepare the demo environment reliably before the talk.

#### Acceptance Criteria

1. WHEN the operator runs the cluster creation script, THE Cluster_Provisioner SHALL create an EKS_Cluster with a control plane and at least one system node group sized to run cluster add-ons.
2. WHEN the cluster creation script is run against an environment that already contains the EKS_Cluster, THE Cluster_Provisioner SHALL detect the existing cluster and complete without recreating it (idempotency).
3. WHEN the EKS_Cluster is created, THE Cluster_Provisioner SHALL configure a local kubeconfig entry that grants the operator `kubectl` access to the EKS_Cluster.
4. WHEN the EKS_Cluster is created, THE Cluster_Provisioner SHALL install the AWS Load Balancer Controller, the Autoscaler (Karpenter), and the CloudWatch observability add-on (Container Insights) required by the Metrics_Stack.
5. IF any step of cluster provisioning fails, THEN THE Cluster_Provisioner SHALL continue attempting remaining independent steps, exit with a non-zero status, and emit an error summary that names every failing step.

### Requirement 2: Demo 1 Multi-Tier Application

**User Story:** As a presenter, I want Demo 1 to run a real multi-tier application, so that the audience sees Kubernetes managing more than a hello-world container.

#### Acceptance Criteria

1. THE Demo_App SHALL consist of three container workloads deployed as separate Kubernetes workload objects (Deployment, StatefulSet, or equivalent), one for the Demo_App_Frontend, one for the Demo_App_API, and one for the Demo_App_Datastore, each with its own pod template.
2. THE Demo_App_Frontend SHALL serve an HTML user interface that issues HTTP requests to the Demo_App_API.
3. WHEN the Demo_App_API receives an HTTP request from the Demo_App_Frontend, THE Demo_App_API SHALL read from or write to the Demo_App_Datastore before returning its HTTP response to the Demo_App_Frontend.
4. WHEN a Demo_App_Datastore pod is deleted and rescheduled onto the EKS_Cluster, THE Demo_App_Datastore SHALL return the same records that were written before the deletion when those records are subsequently read by the Demo_App_API, using a Kubernetes PersistentVolumeClaim or an equivalent persistent storage mechanism as the backing store.
5. WHEN a user submits a write request through the Demo_App_Frontend, THE Demo_App SHALL persist the submitted value in the Demo_App_Datastore and, within 3 seconds, render a response in the Demo_App_Frontend that displays the same value as read back from the Demo_App_Datastore through the Demo_App_API.
6. WHILE the Demo_App_API is running, THE Demo_App_API SHALL send a health check to the Demo_App_Datastore at an interval no greater than 30 seconds, independently of user requests from the Demo_App_Frontend.

### Requirement 3: Demo 1 Deployment Workflow

**User Story:** As a presenter, I want to deploy Demo 1 with `kubectl apply` in front of the audience, so that the declarative Kubernetes loop is visible.

#### Acceptance Criteria

1. WHEN the operator runs the Demo 1 deploy script, THE Deploy_Scripts SHALL apply Kubernetes manifests for the Demo_App_Frontend, Demo_App_API, and Demo_App_Datastore to the EKS_Cluster using `kubectl apply`.
2. WHEN the Demo 1 deploy script is run and Demo_App resources already exist on the EKS_Cluster, THE Deploy_Scripts SHALL reconcile the resources without erroring (idempotency).
3. WHEN Demo 1 manifests are applied, THE Deploy_Scripts SHALL wait indefinitely for all Demo_App pods to report a Ready status before returning success, subject only to interruption by the operator.
4. THE Deploy_Scripts SHALL expose the Demo_App_Frontend through a Kubernetes Service that is reachable from the operator's browser at a stable URL.
5. WHEN all Demo 1 steps run in sequence on a prepared EKS_Cluster, THE Deploy_Scripts SHALL complete within 4 minutes of wall-clock time.

### Requirement 4: Model Weights Storage

**User Story:** As a presenter, I want model weights stored in Amazon S3, so that the Model_Server can stream them into memory without baking them into container images.

#### Acceptance Criteria

1. THE Cluster_Provisioner SHALL create an Amazon S3 bucket that acts as the Model_Weights_Store for Demo 2.
2. WHEN the operator runs the model preparation script, THE Deploy_Scripts SHALL upload the open-weight model artifacts to the Model_Weights_Store.
3. WHEN the Model_Weights_Store already contains the model artifacts, THE Deploy_Scripts SHALL skip the upload step (idempotency).
4. IF the Deploy_Scripts cannot determine whether the model artifacts already exist in the Model_Weights_Store, THEN THE Deploy_Scripts SHALL proceed to upload the artifacts.
5. THE Cluster_Provisioner SHALL grant the Model_Server an IAM role that permits read access to the Model_Weights_Store and denies write access.

### Requirement 5: Model Server

**User Story:** As a presenter, I want a Model_Server running on a dedicated inference node, so that the audience sees a real open-weight LLM serving inference on EKS.

#### Acceptance Criteria

1. THE Model_Server SHALL run as a Kubernetes Deployment configured to schedule only onto dedicated inference nodes.
2. WHEN a Model_Server pod starts, THE Model_Server SHALL load model weights from the Model_Weights_Store into memory before reporting Ready.
3. THE Model_Server SHALL expose an OpenAI-compatible HTTP API that accepts chat completion requests.
4. WHEN the Model_Server receives a chat completion request, THE Model_Server SHALL stream tokens back to the client using the OpenAI streaming response format.
5. IF the Model_Server cannot load weights from the Model_Weights_Store, THEN THE Model_Server SHALL fail its readiness probe and emit a log line naming the failure cause.
6. IF a Model_Server pod exceeds a configured weight-load timeout without reporting Ready, THEN THE Model_Server SHALL fail its liveness probe so Kubernetes restarts the pod.

### Requirement 6: Inference Endpoint

**User Story:** As a presenter, I want the Model_Server exposed through a stable Application Load Balancer endpoint, so that the Chat_UI and any external client can reach it reliably.

#### Acceptance Criteria

1. THE Deploy_Scripts SHALL create a Kubernetes Service and an AWS Application Load Balancer Ingress that route HTTP traffic from the Inference_Endpoint to the Model_Server pods.
2. WHEN the Inference_Endpoint is created, THE Deploy_Scripts SHALL poll the Application Load Balancer's target health for up to 10 minutes and SHALL return success only after at least one target is reported healthy.
3. IF the Application Load Balancer does not report at least one healthy target within the 10-minute wait window, THEN THE Deploy_Scripts SHALL exit with a non-zero status and emit an error message identifying the Inference_Endpoint and its most recent target health state.
4. WHEN a client sends a request to the Inference_Endpoint and at least one Model_Server pod is Ready, THE Inference_Endpoint SHALL forward the request to a Ready Model_Server pod.
5. IF no Model_Server pod is Ready, THEN THE Inference_Endpoint SHALL return an HTTP 503 response indicating no backend is available.

### Requirement 7: Chat UI

**User Story:** As a presenter, I want a chat UI that calls the Inference_Endpoint, so that the audience sees a familiar chat experience powered by the on-cluster model.

#### Acceptance Criteria

1. THE Chat_UI SHALL run as a Kubernetes Deployment on the EKS_Cluster and be reachable from the operator's browser at a stable URL.
2. WHEN a user submits a prompt through the Chat_UI, THE Chat_UI SHALL send an OpenAI-format chat completion request to the Inference_Endpoint.
3. WHEN the Inference_Endpoint streams tokens back, THE Chat_UI SHALL render tokens incrementally in the browser as they arrive.
4. IF the Inference_Endpoint returns an error status, THEN THE Chat_UI SHALL display the error message to the user without crashing the page.

### Requirement 8: Autoscaling with Karpenter

**User Story:** As a presenter, I want Karpenter to provision inference nodes on demand and scale them to zero when idle, so that the audience sees dynamic scaling and I do not pay for idle compute.

#### Acceptance Criteria

1. THE Autoscaler SHALL be configured with a NodePool that provisions EC2 instances suitable for running the Model_Server.
2. WHEN a Model_Server pod is pending because no inference node has capacity, THE Autoscaler SHALL provision an inference node within 5 minutes.
3. WHILE no Model_Server pod is scheduled and an inference node has been idle for the configured consolidation window, THE Autoscaler SHALL terminate that idle inference node while leaving any other inference nodes that are still hosting scheduled workloads running.
4. WHEN an inference node is terminated by the Autoscaler under idle conditions and no other Model_Server pods are scheduled, THE Inference_Stack SHALL retain zero inference nodes until a new inference request arrives.
5. WHEN the Model_Server Deployment is scaled to zero replicas, THE Autoscaler SHALL terminate any remaining inference nodes within the consolidation window.

### Requirement 9: Cold Start Performance

**User Story:** As a presenter, I want cold starts to complete quickly, so that the live demo of scaling from zero fits inside the 5-minute budget.

#### Acceptance Criteria

1. WHEN a request arrives at the Inference_Endpoint with zero inference nodes running, THE Inference_Stack SHALL return the first response token within 2 minutes (Cold_Start_Time under 120 seconds).
2. THE Inference_Stack SHALL stream model weights from the Model_Weights_Store into memory rather than downloading them to local disk before load.
3. THE Deploy_Scripts SHALL configure the Model_Server pod spec to enable parallel container image pulls for the inference node.

### Requirement 10: Observability with CloudWatch and an In-App Metrics Panel

**User Story:** As a presenter, I want live inference metrics visible in the chat UI and a CloudWatch dashboard for the cluster, so that the audience sees live evidence of what the model is doing.

#### Acceptance Criteria

1. THE Cluster_Provisioner SHALL enable CloudWatch Container Insights on the EKS_Cluster via the amazon-cloudwatch-observability add-on.
2. THE Metrics_Stack SHALL expose per-request inference metrics (Time_To_First_Token, token throughput, and request count) from the Model_Server pod through an HTTP stats endpoint.
3. THE Chat_UI SHALL display Time_To_First_Token and token throughput in a live stats panel that updates as requests are processed.
4. THE Deploy_Scripts SHALL create a CloudWatch dashboard that displays the EKS_Cluster node count and Model_Server pod CPU utilization, and SHALL print the dashboard's URL.
5. WHEN a chat completion request is processed by the Model_Server, THE Metrics_Stack SHALL reflect the request's Time_To_First_Token in the Chat_UI stats panel within 5 seconds.
6. WHERE a recorded Time_To_First_Token value equals zero, THE Metrics_Stack SHALL exclude the value from the stats panel or render the value with a visual marker indicating it is a suspected measurement artifact.

### Requirement 11: Demo 2 Deployment Workflow

**User Story:** As a presenter, I want to deploy the entire Inference_Stack from a single script, so that I can run Demo 2 within its 5-minute budget.

#### Acceptance Criteria

1. WHEN the operator runs the Demo 2 deploy script, THE Deploy_Scripts SHALL install and start the Model_Server, Inference_Endpoint, Chat_UI, Metrics_Stack, and Autoscaler configuration on the EKS_Cluster.
2. WHEN the Demo 2 deploy script is run and Inference_Stack resources already exist on the EKS_Cluster, THE Deploy_Scripts SHALL reconcile the resources without erroring (idempotency).
3. WHEN Demo 2 is deployed on a prepared EKS_Cluster with the Model_Weights_Store already populated, THE Deploy_Scripts SHALL complete a scripted rehearsal path (deploy, warm request, observe metrics, scale to zero) within 5 minutes of wall-clock time.
4. THE Deploy_Scripts SHALL print the Chat_UI URL, the CloudWatch dashboard URL, and the Inference_Endpoint URL to standard output on successful completion.

### Requirement 12: Teardown

**User Story:** As a presenter, I want a single script to tear down all demo resources, so that I do not incur ongoing AWS costs after the talk.

#### Acceptance Criteria

1. WHEN the operator runs the teardown script with the `--workloads` scope, THE Teardown_Scripts SHALL delete all Demo_App and Inference_Stack Kubernetes resources from the EKS_Cluster together with the AWS Application Load Balancers, target groups, and PersistentVolume-backed storage volumes that were created to support those workloads.
2. WHEN the operator runs the teardown script with the `--all` scope, THE Teardown_Scripts SHALL delete all Kubernetes resources, the EKS_Cluster, the Model_Weights_Store, and any other AWS resources created by the Cluster_Provisioner.
3. WHEN the teardown script completes with the `--workloads` scope, THE Teardown_Scripts SHALL remove the demo's identifying tag from any remaining AWS resources that were used exclusively by the deleted workloads.
4. WHEN the teardown script completes with the `--all` scope, THE Teardown_Scripts SHALL leave no AWS resources tagged with the demo's identifying tag.
5. IF a teardown step fails, THEN THE Teardown_Scripts SHALL continue attempting subsequent teardown steps and SHALL emit a summary listing every resource that failed to delete.
6. WHEN the teardown script is run against an environment that no longer contains the target resources, THE Teardown_Scripts SHALL complete successfully without erroring (idempotency).

### Requirement 13: Health Checks and Readiness Verification

**User Story:** As a presenter, I want the deploy scripts to verify each component is healthy before returning, so that I do not walk on stage with a broken environment.

#### Acceptance Criteria

1. THE Deploy_Scripts SHALL define a readiness probe for the Demo_App_Frontend, Demo_App_API, Demo_App_Datastore, Model_Server, and Chat_UI components.
2. WHEN a deploy script finishes applying manifests, THE Deploy_Scripts SHALL poll each deployed component's readiness status and return success only after all components report Ready.
3. IF any component fails to reach Ready within a configured timeout, THEN THE Deploy_Scripts SHALL exit with a non-zero status and emit the name of the component and its most recent pod status.
4. IF the readiness poll observes any component in a non-Ready state when the poll completes, THEN THE Deploy_Scripts SHALL exit with a non-zero status rather than reporting success.
5. THE Deploy_Scripts SHALL provide a standalone health-check command that reports the current readiness status of every demo component without modifying cluster state.

### Requirement 14: Live-Demo Fallback Assets

**User Story:** As a presenter, I want a screenshot fallback for each demo, so that I can continue the talk if a live step fails.

#### Acceptance Criteria

1. THE Fallback_Assets SHALL contain, for Demo 1, screenshots that cover cluster status, `kubectl apply` output, pod readiness, and the Demo_App_Frontend rendering a response.
2. THE Fallback_Assets SHALL contain, for Demo 2, screenshots that cover Model_Server pod scheduling, a Chat_UI response with streamed tokens and the live stats panel showing Time_To_First_Token, the CloudWatch dashboard showing the cluster node count, and an inference node being scaled to zero by the Autoscaler.
3. THE Fallback_Assets SHALL be stored inside the spec's directory in the repository and referenced by a `FALLBACK.md` document that maps each demo step to its corresponding screenshot.
4. THE Deploy_Scripts SHALL provide a command that captures a fresh set of fallback screenshots from a dry-run execution.

### Requirement 15: Cost Controls

**User Story:** As a presenter, I want cost controls baked into the demo, so that I do not accidentally leave expensive compute resources running.

#### Acceptance Criteria

1. WHILE no Model_Server pod is Ready or the Model_Server Deployment is configured with zero replicas, THE Inference_Stack SHALL converge the inference node count to zero within the Autoscaler's consolidation window.
2. THE Cluster_Provisioner SHALL apply an identifying AWS resource tag to every resource it creates so those resources can be located and deleted later.
3. THE Deploy_Scripts SHALL provide a command that scales the Model_Server Deployment to zero replicas without deleting the rest of the Inference_Stack.
4. WHEN the operator runs the scale-to-zero command, THE Deploy_Scripts SHALL wait for the Model_Server Deployment to report zero Ready replicas and for the Autoscaler to terminate all inference nodes before returning success.

### Requirement 16: Script Interface Consistency

**User Story:** As a presenter under time pressure, I want every script to behave predictably, so that I can run them from muscle memory during the talk.

#### Acceptance Criteria

1. THE Deploy_Scripts and Teardown_Scripts SHALL be executable shell scripts checked into the repository under a single top-level `scripts/` directory.
2. WHEN any deploy or teardown script is invoked with `--help`, THE script SHALL print its purpose, its required arguments, and its optional flags to standard output.
3. THE Deploy_Scripts and Teardown_Scripts SHALL read AWS region, cluster name, and other environment-specific values from environment variables or a single configuration file rather than from hard-coded literals.
4. IF a required environment variable or tool dependency is missing when a script is invoked, THEN THE script SHALL exit with a non-zero status and emit a message that names the missing variable or dependency.

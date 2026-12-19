# Rendered by scripts/k8s-deploy.sh. PersistentVolumes are generated there.
apiVersion: v1
kind: ConfigMap
metadata: {name: whpg-env, namespace: ${NAMESPACE}}
data:
  SERVICE_DOMAIN: whpg.${NAMESPACE}.svc.cluster.local
  SEGMENT_HOSTS: "${SEGMENT_HOSTS}"
  PRIMARIES_PER_HOST: "${PRIMARIES_PER_HOST}"
  CLIENT_CIDR: ${CLIENT_CIDR}
  SHARED_BUFFERS: ${SHARED_BUFFERS}
  COORDINATOR_VMEM_MB: "${COORDINATOR_VMEM_MB}"
  SEGMENT_VMEM_MB: "${SEGMENT_VMEM_MB}"
---
# Gives every pod a stable name. Do not add another Service for these pods: a second
# reverse DNS name would break the host names in pg_hba.conf.
apiVersion: v1
kind: Service
metadata: {name: whpg, namespace: ${NAMESPACE}}
spec:
  clusterIP: None
  publishNotReadyAddresses: true
  selector: {app: whpg}
  ports: [{name: postgres, port: 5432}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: whpg, namespace: ${NAMESPACE}}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
  ingress:
  - from: [{podSelector: {}}]
  - from: [{ipBlock: {cidr: ${CLIENT_CIDR}}}]
    ports: [{port: 5432, protocol: TCP}]
  egress:
  - to: [{podSelector: {}}]
  - to:
    - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}
      podSelector: {matchLabels: {k8s-app: kube-dns}}
    ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]
---
# No fsGroup: it would change the modes of the data files, which postgres refuses.
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: whpg-segment, namespace: ${NAMESPACE}}
spec:
  serviceName: whpg
  replicas: ${SEGMENT_HOSTS}
  podManagementPolicy: Parallel
  selector: {matchLabels: {app: whpg, role: segment}}
  template:
    metadata: {labels: {app: whpg, role: segment}, annotations: {image-digest: "${IMAGE_DIGEST}"}}
    spec:
      automountServiceAccountToken: false
      enableServiceLinks: false
      setHostnameAsFQDN: true
      terminationGracePeriodSeconds: 150
      securityContext: {runAsNonRoot: true, runAsUser: 7432, runAsGroup: 7432, seccompProfile: {type: RuntimeDefault}}
      containers:
      - name: whpg
        image: ${K8S_IMAGE}
        imagePullPolicy: IfNotPresent
        args: [segment]
        envFrom: [{configMapRef: {name: whpg-env}}]
        readinessProbe: {exec: {command: [probe.sh, segment]}, periodSeconds: 10, timeoutSeconds: 10}
        resources:
          requests: {cpu: "${SEGMENT_CPU}", memory: ${SEGMENT_MEMORY}}
          limits: {cpu: "${SEGMENT_CPU_LIMIT}", memory: ${SEGMENT_MEMORY}}
        securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
        volumeMounts:
        - {name: data, mountPath: /data}
        - {name: shm, mountPath: /dev/shm}
        - {name: ssh, mountPath: /secrets/ssh, readOnly: true}
      volumes:
      - {name: shm, emptyDir: {medium: Memory, sizeLimit: 16Gi}}
      - {name: ssh, secret: {secretName: whpg-ssh, defaultMode: 0444}}
  volumeClaimTemplates:
  - metadata: {name: data}
    spec:
      accessModes: [ReadWriteOnce]
      storageClassName: ""
      resources: {requests: {storage: 1Ti}}
---
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: whpg-coordinator, namespace: ${NAMESPACE}}
spec:
  serviceName: whpg
  replicas: 1
  selector: {matchLabels: {app: whpg, role: coordinator}}
  template:
    metadata: {labels: {app: whpg, role: coordinator}, annotations: {image-digest: "${IMAGE_DIGEST}"}}
    spec:
      automountServiceAccountToken: false
      enableServiceLinks: false
      setHostnameAsFQDN: true
      terminationGracePeriodSeconds: 150
      securityContext: {runAsNonRoot: true, runAsUser: 7432, runAsGroup: 7432, seccompProfile: {type: RuntimeDefault}}
      containers:
      - name: whpg
        image: ${K8S_IMAGE}
        imagePullPolicy: IfNotPresent
        args: [coordinator]
        envFrom: [{configMapRef: {name: whpg-env}}]
        env:
        - {name: WHPG_ADMIN_USER, valueFrom: {secretKeyRef: {name: whpg-admin, key: username}}}
        - {name: WHPG_ADMIN_PASSWORD, valueFrom: {secretKeyRef: {name: whpg-admin, key: password}}}
        ports:
        - {name: postgres, containerPort: 5432, hostPort: 5432, hostIP: ${CLIENT_BIND_IP}}
        readinessProbe: {exec: {command: [probe.sh, coordinator]}, periodSeconds: 10, timeoutSeconds: 10}
        resources:
          requests: {cpu: "${COORDINATOR_CPU}", memory: ${COORDINATOR_MEMORY}}
          limits: {cpu: "${COORDINATOR_CPU_LIMIT}", memory: ${COORDINATOR_MEMORY}}
        securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
        volumeMounts:
        - {name: data, mountPath: /data}
        - {name: shm, mountPath: /dev/shm}
        - {name: ssh, mountPath: /secrets/ssh, readOnly: true}
      volumes:
      - {name: shm, emptyDir: {medium: Memory, sizeLimit: 4Gi}}
      - {name: ssh, secret: {secretName: whpg-ssh, defaultMode: 0444}}
  volumeClaimTemplates:
  - metadata: {name: data}
    spec:
      accessModes: [ReadWriteOnce]
      storageClassName: ""
      resources: {requests: {storage: 1Ti}}

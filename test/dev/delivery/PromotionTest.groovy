package dev.delivery

import org.junit.Test

import static org.junit.Assert.*

class PromotionTest {
    private final String candidate = 'docker.io/acme/orders@sha256:' + ('b' * 64)
    private final String prodManifest = 'apps/orders-prod/deployment.yaml'
    private final Map options = [
        serviceName: 'orders',
        agentLabel: 'kubectl',
        releaseName: 'v2',
        image: candidate,
        sourceRevision: 'a' * 40,
        sandboxRevision: 'c' * 40,
        sandbox: [context: 'kind-sandbox', application: 'orders', namespace: 'orders',
            path: 'apps/orders', kubeconfigCredentialsId: 'sandbox-reader'],
        gitOps: [repository: 'acme/gitops', manifest: prodManifest, credentialsId: 'gitops-writer'],
        smokeTest: 'curl --fail "$DELIVERY_SANDBOX_URL/health"'
    ]

    @Test
    void archivesVerifiedReleaseBeforeOpeningProductionPRWithSameImage() {
        PipelineHarness harness = new PipelineHarness()
        harness.gitOpsFiles[prodManifest] = '''apiVersion: apps/v1
kind: Deployment
metadata:
  name: orders
spec:
  template:
    spec:
      containers:
        - name: orders
          image: docker.io/acme/orders:previous
'''
        harness.load('deploy').promote(options)

        Map verify = harness.events.find { it.type == 'sh' && it.options.label.startsWith('Verify sandbox') }
        Map record = harness.events.find { it.type == 'writeJSON' }
        Map archive = harness.events.find { it.type == 'archive' }
        Map open = harness.events.find { it.type == 'sh' && it.environment.DELIVERY_GITOPS_ACTION == 'open' }
        assertEquals(candidate, verify.environment.DELIVERY_IMAGE)
        assertEquals(options.sandboxRevision, verify.environment.DELIVERY_SANDBOX_REVISION)
        assertEquals('sandbox-verification.json', record.options.file)
        assertEquals('passed', record.options.json.status)
        assertEquals(candidate, record.options.json.image)
        assertEquals(options.sandboxRevision, record.options.json.sandboxRevision)
        assertTrue(harness.events.indexOf(verify) < harness.events.indexOf(archive))
        assertTrue(harness.events.indexOf(archive) < harness.events.indexOf(open))
        assertEquals(candidate, open.environment.DELIVERY_GITOPS_IMAGE)
        assertEquals(options.sandboxRevision, open.environment.DELIVERY_GITOPS_SANDBOX_REVISION)
        assertEquals(prodManifest, open.environment.DELIVERY_GITOPS_MANIFEST)
        assertFalse(harness.events.any { it.name in ['Publish Image', 'Verify'] })
    }

    @Test
    void failedSandboxVerificationStopsBeforeArchivingAndBeforeRequestingGitHubCredentials() {
        PipelineHarness harness = new PipelineHarness()
        harness.failBuild = true
        try {
            harness.load('deploy').promote(options)
            fail('Expected sandbox verification to fail')
        } catch (IllegalStateException exception) {
            assertEquals('build failed', exception.message)
        }
        assertEquals(['Verify Sandbox'], harness.events.findAll { it.type == 'stage' }*.name)
        assertEquals(['sandbox-reader'], harness.events.findAll { it.type == 'withCredentials' }
            .collect { it.bindings[0].credentialsId })
        assertFalse(harness.events.any { it.type == 'archive' })
    }

    @Test
    void rejectsPromotionIntoTheSandboxPath() {
        PipelineHarness harness = new PipelineHarness()
        try {
            harness.load('deploy').promote(options + [gitOps: options.gitOps + [manifest: 'apps/orders/deployment.yaml']])
            fail('Expected promotion target to be rejected')
        } catch (IllegalStateException exception) {
            assertTrue(exception.message.contains('outside the sandbox'))
        }
        assertTrue(harness.events.isEmpty())
    }
}

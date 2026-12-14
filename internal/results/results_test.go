package results

import (
	"os"
	"testing"

	"github.com/sirupsen/logrus"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestMain(m *testing.M) {
	logrus.SetLevel(logrus.DebugLevel)
	code := m.Run()
	os.Exit(code)
}

func TestParseNamespaceFlag(t *testing.T) {
	r, err := parseNamespaceFlag([]string{"get", "pods", "-ntest"})
	require.NoError(t, err)
	assert.Equal(t, "test", *r)

	r, err = parseNamespaceFlag([]string{"get", "pods", "--namespace", "kube-system"})
	require.NoError(t, err)
	assert.Equal(t, "kube-system", *r)

	r, err = parseNamespaceFlag([]string{"get", "pods", "--context", "minikube", "--namespace", "kube-system"})
	require.NoError(t, err)
	assert.Equal(t, "kube-system", *r)
}

func TestResult(t *testing.T) {
	testDatas := []struct {
		fzfResult        string
		cmdUse           string
		cmdArgs          []string
		currentNamespace string
		expectedResult   string
		expectedRemovals []string
	}{
		{"kube-system kube-controller-manager-minikube", "get", []string{"pods", " "}, "kube-system", "kube-controller-manager-minikube", nil},
		{"kube-system coredns-64897985d-nrblm", "get", []string{"pods", "--context", "minikube", "--namespace", "kube-system", ""}, "default", "coredns-64897985d-nrblm", nil},
		{"kube-system kube-controller-manager-minikube", "get", []string{"pods", " "}, "default", "kube-controller-manager-minikube -n kube-system", nil},
		{"kube-system kube-controller-manager-minikube", "get", []string{"pods", "-nkube-system", " "}, "default", "kube-controller-manager-minikube", nil},

		{"kfzf kubectl-fzf-788969b7cb-vf85b", "exec", []string{"-ti", ""}, "default", "kubectl-fzf-788969b7cb-vf85b -n kfzf", nil},
		// Namespace
		{"default 30d kubernetes.io/metadata.name=default", "get", []string{"pods", "-n="}, "default", "-n=default", nil},
		{"default 30d kubernetes.io/metadata.name=default", "get", []string{"pods", "-n"}, "default", "-ndefault", nil},
		{"default 30d kubernetes.io/metadata.name=default", "get", []string{"pods", "-n", " "}, "default", "default", nil},
		// Label
		{"kube-system tier=control-plane", "get", []string{"pods", "-l="}, "default", "-l=tier=control-plane -n kube-system", nil},
		{"kube-system tier=control-plane", "get", []string{"pods", "-l", " "}, "default", "tier=control-plane -n kube-system", nil},
		{"kube-system tier=control-plane", "get", []string{"pods", "-l"}, "default", "-ltier=control-plane -n kube-system", nil},
		// Namespaceless label
		{"beta.kubernetes.io/arch=amd64 1", "get", []string{"nodes", "-l"}, "default", "-lbeta.kubernetes.io/arch=amd64", nil},
		// Field selector
		{"kube-system spec.nodeName=minikube", "get", []string{"pods", "--field-selector="}, "default", "--field-selector=spec.nodeName=minikube -n kube-system", nil},
		{"kube-system spec.nodeName=minikube", "get", []string{"pods", "--field-selector", " "}, "default", "spec.nodeName=minikube -n kube-system", nil},
		{"kube-system coredns-64897985d-nrblm", "get", []string{"pods", "c"}, "default", "coredns-64897985d-nrblm -n kube-system", nil},
		{"apiservices.apiregistration.k8s.io None apiregistration.k8s.io/v1", "get", []string{" "}, "default", "apiservices.apiregistration.k8s.io", nil},

		// -A only widens what fzf lists. Naming one object pins a namespace and
		// kubectl rejects a named resource across all namespaces, so -A has to go.
		{"web web-server-1", "get", []string{"pods", "-A", " "}, "default",
			"web-server-1 -n web", []string{"-A"}},
		// Same, but the object already sits in the current namespace: no -n is
		// added and -A must still go, otherwise kubectl errors out.
		{"web web-server-1", "get", []string{"pods", "-A", " "}, "web",
			"web-server-1", []string{"-A"}},
		{"web web-server-1", "get", []string{"pods", "--all-namespaces", " "}, "default",
			"web-server-1 -n web", []string{"--all-namespaces"}},
		{"web web-server-1", "get", []string{"pods", "--all-namespaces=true", " "}, "default",
			"web-server-1 -n web", []string{"--all-namespaces=true"}},
		// An explicit false keeps kubectl namespace scoped, nothing to remove.
		{"web web-server-1", "get", []string{"pods", "--all-namespaces=false", " "}, "default",
			"web-server-1 -n web", nil},
		// A cluster scoped resource tolerates -A, drop it anyway for consistency.
		{"minikube 1", "get", []string{"nodes", "-A", " "}, "default", "minikube", []string{"-A"}},
		// Selector values stay valid cluster wide, so -A is kept and the namespace
		// suffix dropped: -A would silently override the -n anyway.
		{"kube-system tier=control-plane", "get", []string{"pods", "-A", "-l", " "}, "default",
			"tier=control-plane", nil},
		{"kube-system spec.nodeName=minikube", "get", []string{"pods", "-A", "--field-selector", " "}, "default",
			"spec.nodeName=minikube", nil},
		// Choosing a namespace explicitly contradicts -A, so -A goes.
		{"web 30d kubernetes.io/metadata.name=web", "get", []string{"pods", "-A", "-n", " "}, "default",
			"web", []string{"-A"}},
		// A kubeconfig value is the name in the first column. The columns beside
		// it are there to be read, not to be written to the command line, and no
		// namespace is pinned so nothing is suffixed.
		{"prod prod prod-ns prod-token", "get", []string{"pods", "--context", " "}, "default", "prod", nil},
		{"staging https://staging.example.com", "get", []string{"pods", "--cluster", " "}, "default",
			"staging", nil},
		{"staging-user token", "get", []string{"pods", "--user", " "}, "default", "staging-user", nil},
		// The namespace the user asked for survives the context they pick: it is
		// what they typed, and it is why they are switching context.
		{"prod prod prod-ns prod-token", "get",
			[]string{"pods", "-n", "kube-system", "--context", " "}, "default", "prod", nil},
		// -A says nothing about a context, so it stays too.
		{"prod prod prod-ns prod-token", "get", []string{"pods", "-A", "--context", " "}, "default",
			"prod", nil},
	}
	for _, testData := range testDatas {
		res, err := processResultWithNamespace(testData.cmdUse, testData.cmdArgs, -1, testData.fzfResult, testData.currentNamespace)
		require.NoError(t, err)
		require.Equal(t, testData.expectedResult, res.Completion,
			"Fzf result %s, cmdUse %s, cmdArgs %s, current namespace %s, res: %s", testData.fzfResult, testData.cmdUse,
			testData.cmdArgs, testData.currentNamespace, res.Completion)
		require.Equal(t, testData.expectedRemovals, res.RemoveWords,
			"Fzf result %s, cmdUse %s, cmdArgs %s, current namespace %s", testData.fzfResult, testData.cmdUse,
			testData.cmdArgs, testData.currentNamespace)
		requiresLineEdits, err := RequiresLineEdits(testData.cmdUse, testData.cmdArgs, -1)
		require.NoError(t, err)
		assert.Equal(t, len(testData.expectedRemovals) > 0, requiresLineEdits,
			"Pre-fzf removal decision for cmdArgs %s", testData.cmdArgs)
	}
}

func TestRequiresLineEdits(t *testing.T) {
	testDatas := []struct {
		name     string
		cmdArgs  []string
		cursor   int
		expected bool
	}{
		{name: "no all-namespaces flag", cmdArgs: []string{"pods", " "}, cursor: -1},
		{name: "object name across all namespaces", cmdArgs: []string{"pods", "-A", " "}, cursor: -1, expected: true},
		{name: "long all-namespaces flag", cmdArgs: []string{"pods", "--all-namespaces", " "}, cursor: -1, expected: true},
		{name: "explicitly scoped", cmdArgs: []string{"pods", "--all-namespaces=false", " "}, cursor: -1},
		{name: "label selector remains cluster wide", cmdArgs: []string{"pods", "-A", "-l", " "}, cursor: -1},
		{name: "field selector remains cluster wide", cmdArgs: []string{"pods", "-A", "--field-selector", " "}, cursor: -1},
		{name: "resource type", cmdArgs: []string{"sca", "-A", " "}, cursor: 0},
		{name: "kubeconfig value", cmdArgs: []string{"pods", "-A", "--context", " "}, cursor: -1},
		{name: "flag before the cursor", cmdArgs: []string{"pods", "-A", " ", "-o", "yaml"}, cursor: 2, expected: true},
	}
	for _, testData := range testDatas {
		t.Run(testData.name, func(t *testing.T) {
			actual, err := RequiresLineEdits("get", testData.cmdArgs, testData.cursor)
			require.NoError(t, err)
			assert.Equal(t, testData.expected, actual)
		})
	}
}

func TestRequiresLineEditsEdges(t *testing.T) {
	_, err := RequiresLineEdits("get", []string{"frobnicate", " "}, -1)
	require.Error(t, err)

	actual, err := RequiresLineEdits("exec", []string{"mypod", "--", "sh", "-A", " "}, -1)
	require.NoError(t, err)
	assert.False(t, actual, "arguments after -- belong to the executed command")
}

// Words to the right of the cursor say what the line is about without being what
// is completed, so the same words mean different things depending on where the
// cursor sits.
func TestResultWithCursorLeftOfTheLastWord(t *testing.T) {
	testDatas := []struct {
		name             string
		fzfResult        string
		cmdArgs          []string
		cursor           int
		currentNamespace string
		expectedResult   string
		expectedRemovals []string
	}{
		{
			// The line already carries the namespace, so nothing is suffixed.
			name:      "a pod completed in front of its namespace flag",
			fzfResult: "kube-system coredns-64897985d-nrblm",
			cmdArgs:   []string{"pods", " ", "-n", "kube-system"}, cursor: 1,
			currentNamespace: "default",
			expectedResult:   "coredns-64897985d-nrblm",
		},
		{
			// The reported line, "k get sca<TAB> -n kube-system". The cursor is on the
			// resource type, and the flag behind it must not make this a namespace.
			name:      "a resource type completed in front of a namespace flag",
			fzfResult: "scaledobjects.keda.sh None keda.sh/v1alpha1",
			cmdArgs:   []string{"sca", "-n", "kube-system"}, cursor: 0,
			currentNamespace: "default",
			expectedResult:   "scaledobjects.keda.sh",
		},
		{
			// Removals are found anywhere on the line, not only behind the cursor.
			name:      "-A dropped from in front of the cursor",
			fzfResult: "web web-server-1",
			cmdArgs:   []string{"pods", "-A", " ", "-o", "yaml"}, cursor: 2,
			currentNamespace: "default",
			expectedResult:   "web-server-1 -n web",
			expectedRemovals: []string{"-A"},
		},
	}
	for _, testData := range testDatas {
		t.Run(testData.name, func(t *testing.T) {
			res, err := processResultWithNamespace("get", testData.cmdArgs, testData.cursor,
				testData.fzfResult, testData.currentNamespace)
			require.NoError(t, err)
			assert.Equal(t, testData.expectedResult, res.Completion)
			assert.Equal(t, testData.expectedRemovals, res.RemoveWords)
			requiresLineEdits, err := RequiresLineEdits("get", testData.cmdArgs, testData.cursor)
			require.NoError(t, err)
			assert.Equal(t, len(testData.expectedRemovals) > 0, requiresLineEdits)
		})
	}
}

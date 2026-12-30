"""Run with python3 -B -m unittest discover charts/imageengine-kube/tests."""

from pathlib import Path
import subprocess
import unittest

import yaml


CHART = Path(__file__).resolve().parents[1]


def render(*args):
    return subprocess.check_output([
        "helm", "template", "t", str(CHART), "--namespace", "ie",
        "--kube-version", "1.30.0", *args,
    ])


class ControllerServiceAccountTest(unittest.TestCase):
    def test_only_controller_deployment_changes(self):
        default = render()
        golden = CHART.parents[1] / "tests/golden/imageengine-kube/default.yaml"
        self.assertEqual(default, golden.read_bytes())
        expected = list(yaml.safe_load_all(default))
        controller = next(d for d in expected if d and d["kind"] == "Deployment"
                          and d["metadata"]["name"] == "t-imageengine-kube-controller")
        pod = controller["spec"]["template"]["spec"]
        self.assertNotIn("serviceAccountName", pod)
        self.assertIs(pod["automountServiceAccountToken"], False)

        # Compare every resource, including the bootstrap Job and its RBAC.
        pod["serviceAccountName"] = "external-controller"
        actual = render("--set", "controller.serviceAccount.name=external-controller")
        self.assertEqual(list(yaml.safe_load_all(actual)), expected)

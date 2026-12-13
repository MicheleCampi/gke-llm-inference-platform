"""Unit tests: python3 -m unittest discover -s gpu-dra/remediator"""
import os
import sys
import unittest
import urllib.error

sys.path.insert(0, os.path.dirname(__file__))
import remediator as r  # noqa: E402

METRICS = """# HELP DCGM_FI_DEV_XID_ERROR Value of the last XID error encountered.
# TYPE DCGM_FI_DEV_XID_ERROR gauge
DCGM_FI_DEV_XID_ERROR{gpu="0",UUID="GPU-aaaa-1111",pci_bus_id="00000000:00:04.0",device="nvidia0",modelName="NVIDIA L4",Hostname="n1"} 79
DCGM_FI_DEV_XID_ERROR{gpu="1",UUID="GPU-bbbb-2222",device="nvidia1",modelName="NVIDIA L4",Hostname="n1"} 0
DCGM_FI_DEV_GPU_TEMP{gpu="0",UUID="GPU-aaaa-1111"} 41
"""

SLICES = [
    {"spec": {"driver": "gpu.nvidia.com", "pool": {"name": "n1"}, "devices": [
        {"name": "gpu-0", "attributes": {"uuid": {"string": "GPU-AAAA-1111"}}},
        {"name": "gpu-1", "attributes": {"uuid": {"string": "GPU-bbbb-2222"}}}]}},
]


class FakeApi:
    def __init__(self, conflict=False):
        self.posts = []
        self.conflict = conflict

    def call(self, method, path, body=None):
        if path.startswith("/api/v1/namespaces/"):
            return {"items": [{"status": {"podIP": "10.0.0.1"}}]}
        if path.endswith("/resourceslices"):
            return {"items": SLICES}
        if method == "POST":
            self.posts.append(body)
            if self.conflict:
                raise urllib.error.HTTPError(path, 409, "exists", {}, None)
            return body
        raise AssertionError(path)


class Remediator(unittest.TestCase):
    def run_step(self, text, api=None, done=None, fail=False):
        api = api or FakeApi()
        done = set() if done is None else done
        logs = []

        def scrape(url):
            if fail:
                raise urllib.error.URLError("down")
            return text
        orig, r.scrape = r.scrape, scrape
        try:
            made = r.step(api, "gpu-dra", "app=dcgm-exporter", "9400", {79}, done, log=logs.append, now=lambda: 1.0)
        finally:
            r.scrape = orig
        return api, done, made, logs

    def test_both_names_of_the_xid_field_are_read(self):
        # dcgm-exporter 4.9.0 names field 230 DCGM_FI_DEV_XID_ERROR; the DCGM
        # field itself is DCGM_FI_DEV_XID_ERRORS. A similar name is not read.
        self.assertEqual(r.parse_xids('DCGM_FI_DEV_XID_ERRORS{UUID="GPU-x"} 79'), {"GPU-x": 79})
        self.assertEqual(r.parse_xids('DCGM_EXP_XID_ERRORS_COUNT{UUID="GPU-x",xid="79"} 1'), {})

    def test_only_non_zero_xids_are_read(self):
        self.assertEqual(r.parse_xids(METRICS), {"GPU-aaaa-1111": 79})

    def test_a_fatal_xid_taints_that_gpu_only_with_noexecute(self):
        api, done, made, _ = self.run_step(METRICS)
        self.assertEqual(len(api.posts), 1)
        rule = api.posts[0]
        self.assertEqual(rule["spec"]["deviceSelector"], {"driver": "gpu.nvidia.com", "pool": "n1", "device": "gpu-0"})
        self.assertEqual(rule["spec"]["taint"], {"key": r.TAINT_KEY, "value": "79", "effect": "NoExecute"})
        self.assertEqual(made, ["xid-gpu-aaaa-1111"])

    def test_a_non_fatal_xid_is_left_alone(self):
        api, _, made, _ = self.run_step(METRICS.replace("} 79", "} 13"))
        self.assertEqual((api.posts, made), ([], []))

    def test_the_same_fault_is_acted_on_once(self):
        done = set()
        api = FakeApi()
        self.run_step(METRICS, api=api, done=done)
        self.run_step(METRICS, api=api, done=done)
        self.assertEqual(len(api.posts), 1)

    def test_a_cleared_fault_rearms_the_gpu(self):
        done = set()
        api = FakeApi()
        self.run_step(METRICS, api=api, done=done)
        self.run_step(METRICS.replace("} 79", "} 0"), api=api, done=done)
        self.run_step(METRICS, api=api, done=done)
        self.assertEqual(len(api.posts), 2)

    def test_a_failed_scrape_forgets_nothing(self):
        done = set()
        api = FakeApi()
        self.run_step(METRICS, api=api, done=done)
        _, _, _, logs = self.run_step(METRICS, api=api, done=done, fail=True)
        self.run_step(METRICS, api=api, done=done)
        self.assertEqual(len(api.posts), 1)
        self.assertIn("scrape-failed", logs[0])

    def test_an_existing_rule_counts_as_done(self):
        api, done, made, logs = self.run_step(METRICS, api=FakeApi(conflict=True))
        self.assertEqual(made, ["xid-gpu-aaaa-1111"])
        self.assertIn("already-tainted", logs[0])

    def test_an_unknown_uuid_is_reported_not_tainted(self):
        api, _, made, logs = self.run_step(METRICS.replace("GPU-aaaa-1111", "GPU-zzzz"))
        self.assertEqual((api.posts, made), ([], []))
        self.assertIn("no-device", logs[0])


if __name__ == "__main__":
    unittest.main()

import unittest
from unittest.mock import Mock, patch

import testflight_api as tf


class DistributionTests(unittest.TestCase):
    def setUp(self):
        self.api = Mock()
        self.build = {"id": "four", "attributes": {"version": "4", "expired": False, "processingState": "VALID"}}
        self.detail = {"data": {"attributes": {"internalBuildState": "IN_BETA_TESTING"}}}

    def test_assignment_and_verification(self):
        self.api.rows.side_effect = [iter([]), iter([self.build]), [], iter([self.build]), [{"id": "four"}]]
        self.api.call.side_effect = [
            {"data": {"attributes": {"internalBuildState": "READY_FOR_BETA_TESTING"}}}, {}, self.detail]
        with patch.object(tf.time, "sleep"):
            tf.distribute(self.api, "1.0.0", 4)
        writes = [c for c in self.api.call.call_args_list if c.kwargs.get("body")]
        self.assertEqual(len(writes), 1)
        self.assertEqual(writes[0].args, (f"betaGroups/{tf.GROUP}/relationships/builds",))
        self.assertEqual(writes[0].kwargs["body"]["data"], [{"type": "builds", "id": "four"}])

    def test_already_assigned(self):
        self.api.rows.side_effect = [iter([self.build]), [{"id": "four"}]]
        self.api.call.return_value = self.detail
        tf.distribute(self.api, "1.0.0", 4)
        self.api.call.assert_called_once_with("builds/four/buildBetaDetail")

    def test_read_only_does_not_assign(self):
        self.api.rows.side_effect = [iter([self.build]), []]
        self.api.call.return_value = self.detail
        with self.assertRaises(RuntimeError):
            tf.distribute(self.api, "1.0.0", 4, read_only=True)
        self.api.call.assert_called_once_with("builds/four/buildBetaDetail")

    def test_external_group(self):
        self.api.call.return_value = {"data": {"attributes": {"bundleId": tf.BUNDLE}}}
        self.api.rows.return_value = [{"id": tf.GROUP, "attributes": {"name": "Eli", "isInternalGroup": False}}]
        with self.assertRaises(RuntimeError):
            tf.preflight(self.api)

    def test_invalid_build(self):
        self.build["attributes"]["processingState"] = "INVALID"
        self.api.rows.return_value = iter([self.build])
        with self.assertRaises(RuntimeError):
            tf.distribute(self.api, "1.0.0", 4)
        self.api.call.assert_not_called()

"""Synthetic transport tests: never authenticate or call a provider."""
import os
import unittest
from unittest.mock import MagicMock, patch
from backend.ml import llm_insights as insights
from backend.ml import vertex_insights as vertex

ENV = {'LLM_PROVIDER': 'vertex', 'VERTEX_PROJECT_ID': 'synthetic-project',
       'VERTEX_LOCATION': 'global', 'VERTEX_MODEL': 'gemini-3.1-flash-lite'}


class VertexInsightsTest(unittest.TestCase):
    def setUp(self):
        self.reservation = patch.object(vertex, 'reserve_generation', return_value=True)
        self.reserve = self.reservation.start()
        self.addCleanup(self.reservation.stop)

    def test_budget_denial_or_failure_prevents_provider_auth(self):
        with patch.dict(os.environ, ENV, clear=True), patch.object(vertex.google.auth, 'default') as auth:
            self.reserve.return_value = False
            with self.assertRaises(RuntimeError):
                vertex.generate_text('synthetic', 'synthetic', 15)
            self.reserve.side_effect = RuntimeError('synthetic ledger failure')
            with self.assertRaises(RuntimeError):
                vertex.generate_text('synthetic', 'synthetic', 15)
            auth.assert_not_called()

    def test_oversized_input_and_expensive_model_cannot_spend(self):
        with patch.dict(os.environ, ENV, clear=True):
            with self.assertRaises(ValueError):
                vertex.generate_text('synthetic', 'x' * 8001, 15)
            with patch.dict(os.environ, {'VERTEX_MODEL': 'gemini-expensive'}):
                with self.assertRaises(ValueError):
                    vertex.generate_text('synthetic', 'synthetic', 15)
            self.reserve.assert_not_called()

    def test_local_default_never_authenticates(self):
        with patch.dict(os.environ, {}, clear=True), patch.object(insights, 'generate_text') as call:
            self.assertIn('Likely stable', insights.generate_insight({}))
            call.assert_not_called()

    def test_numeric_boundary_and_existing_response_contract(self):
        with patch.dict(os.environ, ENV, clear=True), patch.object(insights, 'generate_text', return_value='Likely stable. Consider a quiet moment.') as call:
            result = insights.generate_insight({'journal': 'PRIVATE_SYNTHETIC_PROSE',
                                                'sleep_hours': 'PRIVATE_SYNTHETIC_PROSE', 'confidence': .5})
            self.assertIsInstance(result, str)
            self.assertNotIn('PRIVATE_SYNTHETIC_PROSE', str(call.call_args))
            self.assertIn('0.5', call.call_args.args[1])

    def test_failure_empty_and_contradictory_outputs_fall_back(self):
        with patch.dict(os.environ, ENV, clear=True):
            for output in ['', 'A decline tomorrow']:
                with patch.object(insights, 'generate_text', return_value=output):
                    self.assertEqual(insights.generate_insight({'predicted_delta': .5}), insights.fallback_insight(insights.safe_insight_context({'predicted_delta': .5})))
            with patch.object(insights, 'generate_text', side_effect=RuntimeError('synthetic failure')):
                self.assertIn('Likely stable', insights.generate_insight({}))

    def test_authenticated_global_transport_and_limits(self):
        session = MagicMock()
        response = session.__enter__.return_value.post.return_value
        response.status_code = 200
        response.json.return_value = {'candidates': [{'finishReason': 'STOP', 'content': {'parts': [{'text': 'Stable.'}]}}]}
        with patch.dict(os.environ, ENV, clear=True), patch.object(vertex.google.auth, 'default', return_value=(object(), None)) as auth, patch.object(vertex, 'AuthorizedSession', return_value=session) as transport:
            self.assertEqual(vertex.generate_text('system', 'synthetic numeric prompt', 15), 'Stable.')
            auth.assert_called_once()
            self.assertEqual(transport.call_args.kwargs['max_refresh_attempts'], 0)
            call = session.__enter__.return_value.post.call_args
            self.assertEqual(call.args[0], 'https://aiplatform.googleapis.com/v1/projects/synthetic-project/locations/global/publishers/google/models/gemini-3.1-flash-lite:generateContent')
            self.assertEqual(call.kwargs['timeout'], 15)
            self.assertFalse(call.kwargs['allow_redirects'])
            self.assertEqual(call.kwargs['json']['generationConfig']['maxOutputTokens'], 512)
            self.assertEqual(call.kwargs['json']['generationConfig']['thinkingConfig'], {'thinkingLevel': 'MINIMAL'})

    def test_legacy_regional_transport_stays_regional(self):
        session = MagicMock()
        response = session.__enter__.return_value.post.return_value
        response.status_code = 200
        response.json.return_value = {'candidates': [{'finishReason': 'STOP', 'content': {'parts': [{'text': 'Stable.'}]}}]}
        with patch.dict(os.environ, {**ENV, 'VERTEX_MODEL': 'gemini-2.5-flash-lite', 'VERTEX_LOCATION': 'us-central1'}, clear=True), patch.object(vertex.google.auth, 'default', return_value=(object(), None)), patch.object(vertex, 'AuthorizedSession', return_value=session):
            vertex.generate_text('synthetic', 'synthetic', 15)
            call = session.__enter__.return_value.post.call_args
            self.assertIn('https://us-central1-aiplatform.googleapis.com/', call.args[0])
            self.assertIn('/locations/us-central1/', call.args[0])
            self.assertEqual(call.kwargs['json']['generationConfig']['thinkingConfig'], {'thinkingBudget': 0})

    def test_global_is_never_selected_implicitly(self):
        with patch.dict(os.environ, ENV, clear=True), patch.object(vertex.google.auth, 'default') as auth:
            for location in [None, 'us-central1', 'us', 'eu', 'global.evil.invalid']:
                if location is None:
                    os.environ.pop('VERTEX_LOCATION', None)
                else:
                    os.environ['VERTEX_LOCATION'] = location
                with self.assertRaises(ValueError):
                    vertex.generate_text('synthetic', 'synthetic', 15)
            self.reserve.assert_not_called()
            auth.assert_not_called()

    def test_provider_error_codes_do_not_expose_response_messages(self):
        session = MagicMock()
        response = session.__enter__.return_value.post.return_value
        response.status_code = 404
        response.json.return_value = {'error': {'status': 'NOT_FOUND', 'message': 'PRIVATE_SYNTHETIC_PROMPT'}}
        with patch.dict(os.environ, ENV, clear=True), patch.object(vertex.google.auth, 'default', return_value=(object(), None)), patch.object(vertex, 'AuthorizedSession', return_value=session):
            with self.assertRaises(RuntimeError) as error:
                vertex.generate_text('synthetic', 'synthetic', 15)
            self.assertIn('HTTP 404, NOT_FOUND', str(error.exception))
            self.assertNotIn('PRIVATE_SYNTHETIC_PROMPT', str(error.exception))
            response.json.return_value = {'error': {'status': 'PRIVATE_SYNTHETIC_TEXT'}}
            with self.assertRaisesRegex(RuntimeError, 'HTTP 404, UNKNOWN'):
                vertex.generate_text('synthetic', 'synthetic', 15)

    def test_bad_config_rejected_before_credentials(self):
        for setting, value in [('VERTEX_PROJECT_ID', '../private'), ('VERTEX_LOCATION', 'evil.example'), ('VERTEX_MODEL', '../model')]:
            with patch.dict(os.environ, {**ENV, setting: value}, clear=True), patch.object(vertex.google.auth, 'default') as auth:
                with self.assertRaises(ValueError):
                    vertex.generate_text('synthetic', 'synthetic', 15)
                auth.assert_not_called()

    def test_cache_invalidates_on_provider_or_model_change(self):
        from backend.ml.insight_context import insight_cache_key
        with patch.dict(os.environ, ENV, clear=True):
            original = insight_cache_key({'confidence': .5})
            for setting, value in [('LLM_PROVIDER', 'local'), ('VERTEX_MODEL', 'gemini-next'),
                                   ('VERTEX_LOCATION', 'europe-west4')]:
                with patch.dict(os.environ, {setting: value}):
                    self.assertNotEqual(original, insight_cache_key({'confidence': .5}))

    def test_error_blocked_truncated_and_missing_output_rejected(self):
        session = MagicMock()
        response = session.__enter__.return_value.post.return_value
        with patch.dict(os.environ, ENV, clear=True), patch.object(vertex.google.auth, 'default', return_value=(object(), None)), patch.object(vertex, 'AuthorizedSession', return_value=session):
            for status, payload in [(429, {}), (403, {}), (503, {}), (302, {}), (200, {}),
                                    (200, {'candidates': [{'finishReason': 'SAFETY'}]}),
                                    (200, {'candidates': [{'finishReason': 'MAX_TOKENS'}]}),
                                    (200, {'candidates': [{'finishReason': 'STOP', 'content': {'parts': []}}]})]:
                response.status_code, response.json.return_value = status, payload
                with self.assertRaises(RuntimeError):
                    vertex.generate_text('synthetic', 'synthetic', 15)

"""Vertex AI transport. Uses workload identity, never personal API keys.

Only llm_insights' numeric/enum prompt belongs at this boundary. Do not log
requests, responses, auth failures, or tokens here.
"""
import os
import re

from .llm_budget import reserve_generation

import google.auth
from google.auth.transport.requests import AuthorizedSession


def generate_text(system_prompt: str, user_prompt: str, timeout: float) -> str:
    project = os.getenv('VERTEX_PROJECT_ID', '').strip()
    location = os.getenv('VERTEX_LOCATION', 'us-central1').strip()
    model = os.getenv('VERTEX_MODEL', '').strip()
    # Configuration must not turn the authenticated transport into an arbitrary
    # URL or path. Global routing must be explicitly selected, never a fallback.
    if not re.fullmatch(r'[a-z][a-z0-9-]{4,61}[a-z0-9]', project):
        raise ValueError('Set VERTEX_PROJECT_ID to a GCP project ID')
    if location != 'global' and not re.fullmatch(r'[a-z]+-[a-z]+[0-9]+', location):
        raise ValueError('Set VERTEX_LOCATION to a region or explicitly to global')
    if model not in ('gemini-2.5-flash-lite', 'gemini-3.1-flash-lite'):
        raise ValueError('Only the reviewed low-cost Gemini model is enabled')
    if model == 'gemini-3.1-flash-lite' and location != 'global':
        raise ValueError('Gemini 3.1 Flash-Lite requires explicit global routing in this integration')
    if len((system_prompt + user_prompt).encode('utf-8')) > 8000:
        raise ValueError('LLM input exceeds the cost boundary')
    if not reserve_generation():
        raise RuntimeError('Paid generation allowance exhausted')
    credentials, _ = google.auth.default(scopes=['https://www.googleapis.com/auth/cloud-platform'])
    host = 'aiplatform.googleapis.com' if location == 'global' else f'{location}-aiplatform.googleapis.com'
    thinking = {'thinkingLevel': 'MINIMAL'} if model == 'gemini-3.1-flash-lite' else {'thinkingBudget': 0}
    url = (f'https://{host}/v1/projects/{project}'
           f'/locations/{location}/publishers/google/models/{model}:generateContent')
    # One bounded attempt; no automatic generation retries or alternate providers.
    with AuthorizedSession(credentials, refresh_timeout=timeout, max_refresh_attempts=0) as session:
        response = session.post(url, json={
            'systemInstruction': {'parts': [{'text': system_prompt}]},
            'contents': [{'role': 'user', 'parts': [{'text': user_prompt}]}],
            'generationConfig': {'temperature': 0.4, 'maxOutputTokens': 512,
                                 'thinkingConfig': thinking},
        }, timeout=timeout, allow_redirects=False)
        if response.status_code != 200:
            # Preserve actionable codes without exposing provider messages, which
            # can echo request content. Never include response bodies or headers.
            status = 'UNKNOWN'
            try:
                candidate = response.json().get('error', {}).get('status')
                if candidate in ('CANCELLED', 'UNKNOWN', 'INVALID_ARGUMENT', 'DEADLINE_EXCEEDED',
                                 'NOT_FOUND', 'ALREADY_EXISTS', 'PERMISSION_DENIED',
                                 'RESOURCE_EXHAUSTED', 'FAILED_PRECONDITION', 'ABORTED',
                                 'OUT_OF_RANGE', 'UNIMPLEMENTED', 'INTERNAL', 'UNAVAILABLE',
                                 'DATA_LOSS', 'UNAUTHENTICATED'):
                    status = candidate
            except (ValueError, AttributeError, TypeError):
                pass
            raise RuntimeError(f'Vertex generation unavailable (HTTP {response.status_code}, {status})')
        result = response.json()
    candidates = result.get('candidates') or []
    if not candidates or candidates[0].get('finishReason') != 'STOP':
        raise RuntimeError('Vertex response blocked or incomplete')
    parts = candidates[0].get('content', {}).get('parts', [])
    text = ''.join(part.get('text', '') for part in parts if not part.get('thought')).strip()
    if not text or len(text) > 6000:
        raise RuntimeError('Vertex response empty or oversized')
    return text

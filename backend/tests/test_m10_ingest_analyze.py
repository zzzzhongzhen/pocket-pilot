"""M10b 多图关联分析与四合一结构化草稿接口测试。"""

import json

from fastapi.testclient import TestClient
from langchain_core.messages import AIMessage

from app.main import app


class _FakeIngestLLM:
    def __init__(self, payload: dict):
        self.payload = payload

    async def ainvoke(self, messages):
        return AIMessage(content=json.dumps(self.payload, ensure_ascii=False))


def test_ingest_analyze_rejects_image_bytes_field():
    client = TestClient(app)
    resp = client.post(
        "/api/v1/ingest/analyze",
        json={
            "texts": ["星巴克 实付 ¥38.00"],
            "now_iso": "2026-12-12T19:00:00",
            "image_base64": "forbidden",
        },
    )
    assert resp.status_code == 422


def test_ingest_analyze_merges_related_flight_and_hotel(monkeypatch):
    fake_payload = {
        "relation": "merged",
        "relation_reason": "两张截图均为 12 月 19 日上海飞杭州出行凭证，已关联合并",
        "summary": "12月19日杭州差旅行程（含机票与酒店）",
        "drafts": [
            {
                "kind": "calendar",
                "title": "杭州出差：MU5101 航班 + 西湖酒店入住",
                "start_iso": "2026-12-19T09:00:00",
                "end_iso": "2026-12-19T18:00:00",
                "location": "杭州萧山机场 / 西湖酒店",
                "notes": "机票订单与酒店预订已合并",
                "source_indices": [1, 2],
            },
            {
                "kind": "ledger",
                "title": "杭州差旅交通住宿",
                "amount": 1180.0,
                "category": "旅行",
                "ledger_type": "expense",
                "start_iso": "2026-12-19T09:00:00",
                "source_indices": [1, 2],
            },
        ],
    }
    monkeypatch.setattr("app.api.ingest_analyze.get_llm", lambda: _FakeIngestLLM(fake_payload))

    client = TestClient(app)
    resp = client.post(
        "/api/v1/ingest/analyze",
        json={
            "texts": [
                "航班 MU5101 2026-12-19 09:00 上海虹桥-杭州萧山 实付 ¥680",
                "西湖亚朵酒店 入住 2026-12-19 实付 ¥500",
            ],
            "now_iso": "2026-12-12T19:00:00",
        },
    )
    assert resp.status_code == 200
    body = resp.json()
    assert body["relation"] == "merged"
    assert len(body["drafts"]) == 2
    assert body["drafts"][0]["kind"] == "calendar"
    assert body["drafts"][1]["kind"] == "ledger"
    assert body["drafts"][1]["amount"] == 1180.0


def test_ingest_analyze_separates_unrelated_images(monkeypatch):
    fake_payload = {
        "relation": "separate",
        "relation_reason": "咖啡小票与牙科复诊无业务关联，已拆分为两条独立记录",
        "summary": "1笔餐饮记账 + 1条日历提醒",
        "drafts": [
            {
                "kind": "ledger",
                "title": "瑞幸咖啡",
                "amount": 18.0,
                "category": "餐饮",
                "ledger_type": "expense",
                "source_indices": [1],
            },
            {
                "kind": "reminder",
                "title": "口腔医院复诊提醒",
                "start_iso": "2026-12-18T14:00:00",
                "source_indices": [2],
            },
        ],
    }
    monkeypatch.setattr("app.api.ingest_analyze.get_llm", lambda: _FakeIngestLLM(fake_payload))

    client = TestClient(app)
    resp = client.post(
        "/api/v1/ingest/analyze",
        json={
            "texts": [
                "瑞幸咖啡 实付 ¥18.00",
                "口腔医院复诊 12-18 14:00",
            ],
            "now_iso": "2026-12-12T19:00:00",
        },
    )
    assert resp.status_code == 200
    body = resp.json()
    assert body["relation"] == "separate"
    assert [d["kind"] for d in body["drafts"]] == ["ledger", "reminder"]


def test_shots_summarize_aggregates_messy_screenshots(monkeypatch):
    fake_payload = {
        "answer": "你截屏中的汉EV将于近期出保需预约续保 [截图#1]，另有一笔 Google One 月度自动续费 ¥148 可考虑取消 [截图#2]。",
        "highlights": [
            "车辆维保：汉EV 即将出保，需预约检查 [截图#1]",
            "会员订阅：Google One 自动续费 ¥148 [截图#2]",
        ],
    }
    monkeypatch.setattr("app.api.ingest_analyze.get_llm", lambda: _FakeIngestLLM(fake_payload))

    client = TestClient(app)
    resp = client.post(
        "/api/v1/shots/summarize",
        json={
            "query": "最近有什么快到期要处理的事",
            "items": [
                {"index": 1, "captured_date": "2026-12-10", "summary": "汉EV 出保", "ocr_text": "您的爱车汉EV即将出保"},
                {"index": 2, "captured_date": "2026-12-11", "summary": "Google One", "ocr_text": "Google One 会员续费 ¥148"},
            ],
        },
    )
    assert resp.status_code == 200
    body = resp.json()
    assert "汉EV" in body["answer"]
    assert len(body["highlights"]) == 2

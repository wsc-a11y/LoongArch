# -*- coding: utf-8 -*-
"""
extract_pdf_to_md.py —— 将《龙架构32位精简版参考手册.pdf》全文提取为 markdown 文件
输出: 龙架构32位精简版参考手册.md (项目根目录)
用法: python extract_pdf_to_md.py  (依赖 landmark 环境中的 PyMuPDF: import fitz)
"""
import os
from collections import Counter

import fitz

BASE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(BASE, "龙架构32位精简版参考手册.pdf")
DST = os.path.join(BASE, "龙架构32位精简版参考手册.md")


def estimate_body_size(doc):
    """统计前 10 页最常见的字号作为正文基准"""
    cnt = Counter()
    for i in range(min(10, len(doc))):
        d = doc[i].get_text("dict")
        for b in d["blocks"]:
            if b.get("type") != 0:
                continue
            for l in b["lines"]:
                for s in l["spans"]:
                    if s["text"].strip():
                        cnt[round(s["size"], 1)] += len(s["text"])
    return cnt.most_common(1)[0][0]


def line_to_md(line, body_size):
    """把一行 spans 拼成文本; 尺寸明显大于正文的行视为标题, 返回 (文本, 标题级数)"""
    spans = sorted(line["spans"], key=lambda s: s["bbox"][0])
    max_size = max(s["size"] for s in spans)
    ratio = max_size / body_size
    txt = " ".join(s["text"] for s in spans).strip()
    if not txt:
        return "", None
    if ratio >= 1.55:
        return txt, 1
    if ratio >= 1.38:
        return txt, 2
    if ratio >= 1.2:
        return txt, 3
    return txt, None


def collect_header_lines(doc):
    """统计每页顶部区域(y<7%页高)的行文本, 返回在超过 1/3 页面中重复出现的页眉集合"""
    counts = {}
    pages = len(doc)
    for i in range(pages):
        d = doc[i].get_text("dict")
        for b in d["blocks"]:
            if b.get("type") != 0:
                continue
            for l in b["lines"]:
                if l["bbox"][1] < doc[i].rect.height * 0.07:
                    txt = " ".join(s["text"] for s in l["spans"]).strip()
                    if len(txt) > 2:
                        counts[txt] = counts.get(txt, 0) + 1
    return {t for t, c in counts.items() if c > pages / 3}


def page_to_md(page, body_size, headers):
    """提取一页: 按 (y, x) 排序行, 保留阅读顺序 (兼容双栏/表格), 过滤页眉"""
    d = page.get_text("dict")
    lines = []
    for b in d["blocks"]:
        if b.get("type") != 0:
            continue
        for l in b["lines"]:
            lines.append(l)
    # y 粗分组排序(容忍行高差), 同组内按 x
    lines.sort(key=lambda l: (round(l["bbox"][1] / 10), l["bbox"][0]))

    out = []
    for l in lines:
        txt, lvl = line_to_md(l, body_size)
        if not txt or txt in headers:
            continue
        if lvl == 1:
            out.append("\n# " + txt)
        elif lvl == 2:
            out.append("\n## " + txt)
        elif lvl == 3:
            out.append("\n### " + txt)
        else:
            out.append(txt)
    return "\n".join(out)


def main():
    doc = fitz.open(SRC)
    body_size = estimate_body_size(doc)
    headers = collect_header_lines(doc)
    print("正文基准字号: %.1f pt, 共 %d 页, 页眉 %d 种" % (body_size, len(doc), len(headers)))

    parts = []
    for i in range(len(doc)):
        page_md = page_to_md(doc[i], body_size, headers)
        parts.append("<!-- 第 %d 页 -->\n%s" % (i + 1, page_md))
    text = "\n\n".join(parts)

    with open(DST, "w", encoding="utf-8") as f:
        f.write(text)

    print("已写入: %s  (%d 字符)" % (DST, len(text)))


if __name__ == "__main__":
    main()

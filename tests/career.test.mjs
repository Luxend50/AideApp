import test from 'node:test';
import assert from 'node:assert/strict';
import * as pdfjs from 'pdfjs-dist/legacy/build/pdf.mjs';
import { extractPdfText } from '../js/career.js';

function pdfFile(text) {
  const content = `BT /F1 12 Tf 72 720 Td (${text}) Tj ET`;
  const objects = [
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
    `<< /Length ${content.length} >>\nstream\n${content}\nendstream`
  ];
  let pdf = '%PDF-1.4\n';
  const offsets = [0];
  objects.forEach((object, index) => {
    offsets.push(pdf.length);
    pdf += `${index + 1} 0 obj\n${object}\nendobj\n`;
  });
  const xref = pdf.length;
  pdf += `xref\n0 ${offsets.length}\n0000000000 65535 f \n`;
  offsets.slice(1).forEach(offset => { pdf += `${String(offset).padStart(10, '0')} 00000 n \n`; });
  pdf += `trailer\n<< /Size ${offsets.length} /Root 1 0 R >>\nstartxref\n${xref}\n%%EOF\n`;
  return new File([pdf], 'cv.pdf', { type: 'application/pdf' });
}

test('extracts text from a real PDF without uploading it', async () => {
  assert.match(await extractPdfText(pdfFile('Product manager healthcare analytics'), pdfjs), /Product manager healthcare analytics/);
});

test('rejects invalid, oversized and image-only PDFs without replacing notes', async () => {
  await assert.rejects(extractPdfText(new File(['not a PDF'], 'cv.pdf'), pdfjs), /does not appear/);
  await assert.rejects(extractPdfText(new File(['%PDF-'], 'cv.txt'), pdfjs), /Choose a PDF/);
  await assert.rejects(extractPdfText({ name: 'cv.pdf', size: 5 * 1024 * 1024 + 1 }, pdfjs), /5 MB/);
  await assert.rejects(extractPdfText(pdfFile(''), pdfjs), /No text was found/);
});

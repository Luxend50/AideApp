const PDF_LIMIT = 5 * 1024 * 1024;
const TEXT_LIMIT = 50000;

export async function extractPdfText(file, pdfjs) {
  if (!file || !/\.pdf$/i.test(file.name)) throw new Error('Choose a PDF file.');
  if (!file.size || file.size > PDF_LIMIT) throw new Error('Choose a PDF no larger than 5 MB.');
  const data = await file.arrayBuffer();
  const bytes = new Uint8Array(data);
  if (!new TextDecoder('latin1').decode(bytes.subarray(0, 1024)).includes('%PDF-')) {
    throw new Error('This file does not appear to be a PDF.');
  }
  const task = pdfjs.getDocument({
    data, isEvalSupported: false, cMapUrl: '/pdfjs/cmaps/', cMapPacked: true,
    standardFontDataUrl: '/pdfjs/standard_fonts/', wasmUrl: '/pdfjs/wasm/'
  });
  let document;
  try {
    document = await task.promise;
    const pages = [];
    let length = 0;
    for (let number = 1; number <= document.numPages; number++) {
      const page = await document.getPage(number);
      const content = await page.getTextContent();
      const text = content.items.map(item => item.str || '').join(' ');
      length += text.length + 1;
      if (length > TEXT_LIMIT) throw new Error('The extracted CV text is too long to save (maximum 50,000 characters).');
      pages.push(text);
    }
    const text = pages.join('\n').trim();
    if (!text) throw new Error('No text was found. Scanned-image PDFs need OCR; use a text-based PDF or paste your notes.');
    return text;
  } finally {
    await task.destroy();
  }
}

# Mapae

Business card scanner & manager.
명함 스캔·관리 앱.

## Features

- 명함 촬영 → OCR로 이름·회사·연락처 자동 입력 (Azure DI → Gemini → OCR.space 폴백)
- 명함첩: 카테고리, 태그, 검색, 엑셀 내보내기
- 내 명함 링크 공유
- 팀 공유, CRM 칸반
- 수신 전화 시 명함 오버레이 (Android)
- ko / en / zh

## Stack

Flutter · Riverpod · Supabase · ML Kit · OpenCV · Gemini

## Run

```bash
flutter pub get
flutter run
```

`.env`

```
SUPABASE_URL=
SUPABASE_ANON_KEY=
GEMINI_API_KEY=
AZURE_DI_ENDPOINT=
AZURE_DI_KEY=
OCR_API_KEY=
GOOGLE_WEB_CLIENT_ID=
GOOGLE_IOS_CLIENT_ID=
```

DB: `supabase/full_schema.sql`

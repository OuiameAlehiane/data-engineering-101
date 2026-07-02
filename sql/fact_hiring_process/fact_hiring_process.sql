--------------------------------------------------------------------------------
-- FACT_HIRING_PROCESS
--
-- Objectif : fusionner les deux requêtes KPI existantes
--   (1) Private Sector Hiring Process Speed
--   (2) Number of job opportunities offered to terminated employees
-- dans une seule table de faits, suivant le même style que FACT_OMANI_EMP_DETAILS
-- (une ligne = un événement "candidat x vacance", avec des FK vers les dimensions
-- dim_job_vacancy_detail, dim_BUSINESS_LOCATION, etc.)
--
-- Grain retenu : (NATIONAL_ID, VAC_REF_NUM)
--   -> un candidat peut être "matché/offert" sur une vacance (flux jv_candidates_initial_match)
--      et/ou effectivement "recruté" via un mouvement d'emploi (flux nm_emp_movement).
--   Les deux requêtes sources pivotent toutes les deux autour de ce couple
--   (national_id, vac_ref_num) + nm_emp_movement, c'est donc la clé naturelle de fusion.
--
-- Pourquoi FULL OUTER JOIN et pas INNER : les deux requêtes originales ont des
-- populations différentes (KPI1 = personnes recrutées au privé après le 01/01/2026,
-- KPI2 = candidats "matchés" depuis 2025, recrutés ou non). En gardant les deux flux
-- au niveau du fait et en les qualifiant via des flags, la table sert aux deux KPIs
-- (et à d'autres futurs) sans dupliquer la logique de filtrage dans l'ETL.
--------------------------------------------------------------------------------

--------------------------------------------------------------------------------
-- 1. DDL de la table de faits
--------------------------------------------------------------------------------
CREATE TABLE EMPLOYMENT_SERVICES.FACT_HIRING_PROCESS (
    HIRING_FACT_ID                  NUMBER          GENERATED ALWAYS AS IDENTITY PRIMARY KEY,

    -- Dimension Personne (FK -> DIM_PERSON.NATIONAL_ID / NMR.nmr_registration)
    NATIONAL_ID                     VARCHAR2(20)    NOT NULL,
    REGISTRATION_NO                 NUMBER,
    OCCUPATION_CODE                 VARCHAR2(16),

    -- Dimension Vacance (FK -> dim_job_vacancy_detail.VAC_REF_NUM)
    VAC_REF_NUM                     NUMBER(18),
    VAC_DATE                        DATE,
    VAC_LABOUR_OFFICE_ID            NUMBER(12,2),

    -- Flux "offre / matching" (source : jv_candidates_initial_match)
    CANDIDATES_INITIAL_MATCH_ID     NUMBER,
    CANDIDATES_INITIAL_MATCH_DATE   DATE,

    -- Flux "recrutement / mouvement" (source : nm_emp_movement)
    EMP_MOVEMENT_ID                 NUMBER,
    SEL_DATE                        DATE,           -- présence => le candidat provient d'un mouvement (pool "employé licencié/terminé")
    SEL_CREATED_DATE                DATE,           -- dernier mouvement retenu pour (national_id, vac_ref_num)

    -- Dimension Sponsor / Entreprise (FK -> DIM_COMPANY.COMPANY_ID)
    COMPANY_ID                      NUMBER,
    LEGAL_TYPE                      VARCHAR2(10),
    CONTRACT_NO                     VARCHAR2(30),
    JOB_STATUS_ID                   NUMBER,

    -- Mesures et flags calculés à l'ETL (pour éviter de refaire les jointures/filtres à chaque requête KPI)
    IS_PRIVATE_SECTOR_FLAG          NUMBER(1)       DEFAULT 0 NOT NULL,
    IS_TERMINATED_EMPLOYEE_FLAG     NUMBER(1)       DEFAULT 0 NOT NULL,
    IS_ACTIVE_CONTRACT_FLAG         NUMBER(1)       DEFAULT 0 NOT NULL,
    DAYS_TO_HIRE                    NUMBER
);

COMMENT ON TABLE EMPLOYMENT_SERVICES.FACT_HIRING_PROCESS IS
    'Fait unifié candidat x vacance : combine le flux de matching (jv_candidates_initial_match) et le flux de recrutement (nm_emp_movement). Alimente les deux KPI de vitesse de recrutement et d''opportunités offertes aux employés licenciés.';

CREATE INDEX IX_FACT_HIRING_NATID_VAC ON EMPLOYMENT_SERVICES.FACT_HIRING_PROCESS (NATIONAL_ID, VAC_REF_NUM);
CREATE INDEX IX_FACT_HIRING_TERM_FLAG ON EMPLOYMENT_SERVICES.FACT_HIRING_PROCESS (IS_TERMINATED_EMPLOYEE_FLAG);
CREATE INDEX IX_FACT_HIRING_PRIV_FLAG ON EMPLOYMENT_SERVICES.FACT_HIRING_PROCESS (IS_PRIVATE_SECTOR_FLAG);


--------------------------------------------------------------------------------
-- 2. Vues de dimension (réutilisent les tables/vues existantes, pas de duplication de données)
--------------------------------------------------------------------------------
CREATE OR REPLACE VIEW EMPLOYMENT_SERVICES.DIM_PERSON AS
SELECT
    r.national_id,
    r.registration_no,
    TO_CHAR(r.new_national_id)                                             AS civil_number,
    NVL(
        r.first_name || ' ' || r.second_name || ' ' || r.third_name || ' ' || r.tribe_name,
        r.first_name_eng || ' ' || r.second_name_eng || ' ' || r.third_name_eng || ' ' || r.tribe_name_eng
    )                                                                       AS employee_name_arabic,
    NVL(
        r.first_name_eng || ' ' || r.second_name_eng || ' ' || r.third_name_eng || ' ' || r.tribe_name_eng,
        r.first_name || ' ' || r.second_name || ' ' || r.third_name || ' ' || r.tribe_name
    )                                                                       AS employee_name_english,
    r.occupation_code
FROM NMR.nmr_registration r;

CREATE OR REPLACE VIEW EMPLOYMENT_SERVICES.DIM_COMPANY AS
SELECT
    c.id                            AS company_id,
    CAST(c.cr_number AS VARCHAR2(50)) AS cr_number,
    COALESCE(c.name_ar, c.name_en)  AS sponsor_name,
    c.legal_type
FROM AMMSPRD.momp_company c;


--------------------------------------------------------------------------------
-- 3. ETL : chargement de FACT_HIRING_PROCESS
--    (full refresh ; passer en MERGE sur (NATIONAL_ID, VAC_REF_NUM) pour un chargement incrémental)
--------------------------------------------------------------------------------
TRUNCATE TABLE EMPLOYMENT_SERVICES.FACT_HIRING_PROCESS;

INSERT INTO EMPLOYMENT_SERVICES.FACT_HIRING_PROCESS (
    NATIONAL_ID, REGISTRATION_NO, OCCUPATION_CODE,
    VAC_REF_NUM, VAC_DATE, VAC_LABOUR_OFFICE_ID,
    CANDIDATES_INITIAL_MATCH_ID, CANDIDATES_INITIAL_MATCH_DATE,
    EMP_MOVEMENT_ID, SEL_DATE, SEL_CREATED_DATE,
    COMPANY_ID, LEGAL_TYPE, CONTRACT_NO, JOB_STATUS_ID,
    IS_PRIVATE_SECTOR_FLAG, IS_TERMINATED_EMPLOYEE_FLAG, IS_ACTIVE_CONTRACT_FLAG,
    DAYS_TO_HIRE
)
WITH
-- Flux "offre / matching" : issu de la requête KPI2 (jv_candidates_initial_match -> ... -> nm_emp_movement)
match_stream AS (
    SELECT
        C.national_id,
        M.id                AS candidates_initial_match_id,
        M.created_date      AS candidates_initial_match_date,
        jvd.vac_ref_num,
        C.emp_movement_id,
        R.sel_date
    FROM EMPLOYMENT_SERVICES.jv_candidates_initial_match       M
    JOIN EMPLOYMENT_SERVICES.jv_candidate_pre_application      PRE ON PRE.jv_candidates_initial_match_id = M.id
    JOIN EMPLOYMENT_SERVICES.jv_candidate_application           C  ON PRE.jv_candidate_application_id = C.id
    JOIN EMPLOYMENT_SERVICES.job_vacancy_detail                jvd ON jvd.id = M.vacdetail_id
    LEFT JOIN EMPLOYMENT_SERVICES.nm_emp_movement               R  ON C.emp_movement_id = R.id
),
-- Flux "recrutement / mouvement" : issu de la requête KPI1 (nmr_registration -> nm_employment_registry -> nm_emp_movement)
hire_stream AS (
    SELECT
        r.national_id,
        r.registration_no,
        n.company_id,
        n.contract_no,
        n.status_id           AS job_status_id,
        c.legal_type,
        em.vac_ref_num,
        em.sel_created_date,
        v.vac_date,
        v.vac_labour_office_id
    FROM NMR.nmr_registration r
    JOIN EMPLOYMENT_SERVICES.nm_employment_registry n
        ON r.registration_no = n.registration_no
    LEFT JOIN AMMSPRD.momp_company c
        ON c.id = n.company_id
    JOIN (
        SELECT national_id, vac_ref_num, MAX(sel_created_date) AS sel_created_date
        FROM EMPLOYMENT_SERVICES.nm_emp_movement
        GROUP BY national_id, vac_ref_num
    ) em
        ON em.national_id = r.national_id
    LEFT JOIN EMPLOYMENT_SERVICES.job_vacancy v
        ON v.vac_ref_num = em.vac_ref_num
    WHERE n.resg_date IS NULL
      AND NOT EXISTS (
            SELECT 1
            FROM EMPLOYMENT_SERVICES.LOG_PTC_CLOSE lptc
            WHERE lptc.contract_no = n.contract_no
      )
)
SELECT
    NVL(ms.national_id, hs.national_id)          AS national_id,
    hs.registration_no,
    NULL                                          AS occupation_code,   -- rattaché via DIM_PERSON au moment de la requête KPI
    NVL(ms.vac_ref_num, hs.vac_ref_num)          AS vac_ref_num,
    hs.vac_date,
    hs.vac_labour_office_id,
    ms.candidates_initial_match_id,
    ms.candidates_initial_match_date,
    ms.emp_movement_id,
    ms.sel_date,
    hs.sel_created_date,
    hs.company_id,
    hs.legal_type,
    hs.contract_no,
    hs.job_status_id,
    CASE WHEN hs.legal_type IS NOT NULL AND hs.legal_type NOT IN ('GOV') THEN 1 ELSE 0 END AS is_private_sector_flag,
    CASE WHEN ms.sel_date IS NOT NULL THEN 1 ELSE 0 END                                    AS is_terminated_employee_flag,
    CASE WHEN hs.national_id IS NOT NULL THEN 1 ELSE 0 END                                 AS is_active_contract_flag,
    CASE WHEN hs.sel_created_date IS NOT NULL AND hs.vac_date IS NOT NULL
         THEN hs.sel_created_date - hs.vac_date END                                        AS days_to_hire
FROM match_stream ms
FULL OUTER JOIN hire_stream hs
    ON ms.national_id = hs.national_id
   AND ms.vac_ref_num = hs.vac_ref_num;

COMMIT;


--------------------------------------------------------------------------------
-- 4. KPI 1 réécrit : Private Sector Hiring Process Speed
--------------------------------------------------------------------------------
SELECT
    p.civil_number,
    p.employee_name_arabic,
    comp.cr_number             AS CrNumber,
    comp.sponsor_name          AS SponsorName,
    f.vac_ref_num,
    occ.occupation_ar,
    lb.labor_office_name,
    f.vac_date,
    f.sel_created_date,
    ROUND(AVG(f.days_to_hire), 2) AS avg_days
FROM EMPLOYMENT_SERVICES.FACT_HIRING_PROCESS f
JOIN EMPLOYMENT_SERVICES.DIM_PERSON  p    ON p.national_id = f.national_id
LEFT JOIN EMPLOYMENT_SERVICES.DIM_COMPANY comp ON comp.company_id = f.company_id
LEFT JOIN vw_occupation_cleverness_new occ ON occ.occupation_code = p.occupation_code
LEFT JOIN vw_labor_office_location    lb   ON f.vac_labour_office_id = lb.labor_office_id AND lb.language_id = 2
WHERE f.is_private_sector_flag = 1
  AND f.is_active_contract_flag = 1
  AND f.job_status_id = 1
  AND f.sel_created_date >= DATE '2026-01-01'
GROUP BY
    p.civil_number, p.employee_name_arabic, comp.cr_number, comp.sponsor_name,
    f.vac_ref_num, occ.occupation_ar, lb.labor_office_name, f.vac_date, f.sel_created_date
ORDER BY f.vac_date;


--------------------------------------------------------------------------------
-- 5. KPI 2 réécrit : Number of job opportunities offered to terminated employees
--------------------------------------------------------------------------------
SELECT
    f.national_id,
    p.employee_name_arabic AS Ter_Name,
    COUNT(DISTINCT f.vac_ref_num) AS vac_ref_num
FROM EMPLOYMENT_SERVICES.FACT_HIRING_PROCESS f
JOIN EMPLOYMENT_SERVICES.DIM_PERSON p ON p.national_id = f.national_id
WHERE f.is_terminated_employee_flag = 1
  AND f.candidates_initial_match_date BETWEEN DATE '2025-01-01' AND TRUNC(SYSDATE)
GROUP BY f.national_id, p.employee_name_arabic;
